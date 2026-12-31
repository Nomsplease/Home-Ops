# AGENTS.md

Entry point for **any** AI agent (Claude Code, Codex, Cursor, aider, a plain chat model with shell access, ...) working in this repo for the first time. This file is self-contained — everything needed to understand the repo's architecture, conventions, tooling, CI and the repo-specific skills lives here.

## 1. What this repo is

GitOps-managed Kubernetes homelab. Fedora CoreOS (kubeadm) → Kubernetes → Flux CD → Helm/Kustomize. App groups span media, home automation, game servers (Agones + Gameplane), LLM tooling, and observability.

- **Hosting:** primary repo is self-hosted Forgejo (`git.noms.tv/Homelab/Home-Ops`), mirrored read-only to GitHub. Do your actual work against Forgejo — use the `tea` CLI or the `forgejo-mcp` MCP tools, not `gh`.
- **Cluster:** 3-node Fedora CoreOS cluster (`k8s-1/2/3`, `10.1.10.6`–`.8`), bootstrapped with `kubeadm` (not Talos, not k3s — some legacy Taskfiles under `.taskfiles/` reference a Talos-based design as leftover template cruft; ignore them, follow this file instead).
- **GitOps flow:** push to `main` → Flux (`flux-system`, watching `GitRepository: flux-system`) reconciles the root `Kustomization` at `kubernetes/flux/cluster/ks.yaml` → cascades through every app group's `ks.yaml`. Flux doesn't pull raw git directly — `main` is pushed as a signed OCI artifact by CI first (see §6, `flux-oci-push.yaml`), which is what actually triggers reconciliation.
- **CNI / ingress:** Cilium as CNI; Envoy Gateway (Gateway API) for all ingress — `HTTPRoute` only, **never `Ingress`** — there is no ingress-nginx anywhere in this repo.
- **Storage:** Rook-Ceph provides the `ceph-block` StorageClass (RBD, RWO).
- **Database:** one shared CloudNativePG cluster (`postgres`, namespace `databases`) plus a pooler Service — apps do not run their own CNPG `Cluster`.
- **Backups:** `kopiur` (namespace `kopiur-system`, snapshot-based, kopia-backed) for app PVCs; VolSync also runs cluster-wide for PVC replication/snapshots.
- **Secrets:** External Secrets Operator + 1Password Connect for every app secret — nothing is ever committed in the clear.
- **No CI test/lint suite exists.** `.forgejo/workflows/` only has build/push/pull-image automation (§6), not a linter. Validation is manual (`kubectl kustomize`, §8).
- **`${SECRET_DOMAIN}` placeholder** — never hardcode the real domain in a committed manifest, doc, or script. Use the literal string `${SECRET_DOMAIN}`; it's substituted cluster-wide at runtime via the `cluster-secrets` Kustomize component. A handful of older apps (homeassistant, n8n, tasmoadmin, zwave-js-ui, node-red, zigbee2mqtt) hardcode the literal domain — that's legacy drift, not a pattern to copy into new work. Before committing, grep for it: `grep -rn '\.hme\.\|noms\.tv' kubernetes/ | grep -v '\${SECRET_DOMAIN}'` (adjust the literal domain fragment to whatever the real one is on the machine you're on — don't commit the result of resolving it).

## 2. Repository layout

```
kubernetes/
├── apps/                    # Application deployments by group (== namespace, one dir per group)
│   ├── cert-manager/        # TLS certificate issuance
│   ├── databases/           # CloudNativePG (shared postgres cluster + pooler)
│   ├── default/             # General-purpose apps (e.g. actual-budget)
│   ├── external-secrets/    # External Secrets Operator + 1Password Connect
│   ├── flux-system/         # Flux operator/instance install
│   ├── forgejo/             # Self-hosted Forgejo + runners
│   ├── games/                # Agones + game server Fleets/GameServers (Gameplane control panel)
│   ├── home/                 # Home automation
│   ├── kopiur-system/        # Backup/snapshot system (kopiur)
│   ├── kube-system/          # Cilium, CoreDNS, metrics-server
│   ├── llm/                   # LLM-related workloads
│   ├── media/                 # Media stack
│   ├── network/               # Envoy Gateway, external-dns, etc.
│   ├── observability/         # Prometheus/Grafana-style stack
│   ├── rook-ceph/             # Ceph storage (ceph-block StorageClass)
│   ├── security/              # Security tooling
│   └── virtualization/        # KubeVirt/virtualization
├── components/               # Reusable Kustomize components
│   ├── anubis/                # proof-of-work bot-mitigation proxy component
│   ├── cluster-secrets/       # Cluster-wide ExternalSecret (e.g. SECRET_DOMAIN substitution)
│   ├── kopiur/                 # backup/, secret/ — wired into app-template PVCs
│   ├── oidc/                   # Shared OIDC wiring
│   ├── postgres/               # base/, cert/, pass/ — per-app CNPG Database/DatabaseRole provisioning
│   └── zeroscaler/             # Scale-to-zero component
└── flux/cluster/ks.yaml       # Root Flux Kustomization -> ./kubernetes/apps

bootstrap/
├── helmfile/                 # helmfile-driven CRDs + core apps installed before Flux exists
│   ├── crds.yaml
│   ├── apps.yaml
│   └── defaults.yaml
├── kustomize/apps/            # Namespaces + External Secrets applied before Flux bootstraps
└── mod.just                   # `just bootstrap` recipes

fcos/                  # Fedora CoreOS image build (Butane/Ignition, bootc) — see fcos-image.yaml, §6
ansible/                # Node provisioning playbooks (inventory/, playbooks/, roles/)
.taskfiles/             # Taskfile.yaml task-runner recipes (bootstrap, cnpg, kubernetes, volsync, workstation —
                        # some reference an older Talos-based design; match what this file/mod.just describe, not these)
.forgejo/workflows/     # Forgejo Actions CI (see §6)
Scripts/
├── Kubernetes/          # PVC migration/extraction helper scripts
└── Renovate/             # postUpgradeTasks scripts (e.g. regen-agones-crds.sh, regen-cdi-manifests.sh)
memory/                 # Git-tracked standing notes for AI sessions in this repo (see §9)
```

## 3. Common commands

All commands use `just` (task runner) — run `just -l` to list everything live. `.justfile` at the repo root includes `bootstrap`, `kube` (from `kubernetes/mod.just`), `fcos`, and `ansible` modules.

### Bootstrap (initial cluster setup)

```bash
just bootstrap cluster        # Full end-to-end bootstrap (base manifests + CRDs -> core apps via helmfile)
```

Internally this chains: waiting for nodes to register, applying `bootstrap/kustomize/apps` (namespaces, External Secrets) + CRDs from `bootstrap/helmfile/crds.yaml`, then `helmfile sync` on `bootstrap/helmfile/apps.yaml` for the core apps Flux itself depends on (CNI, etc.) before Flux takes over. OS provisioning (Fedora CoreOS install + kubeadm join) is handled by the separate `fcos/` + `ansible/` flow, not this repo's bootstrap.

### Kubernetes operations (`just kube ...`)

```bash
just kube apply-ks <ns> <ks>        # Render (via flux-local) and apply a local Flux Kustomization
just kube delete-ks <ns> <ks>       # Render and delete a local Flux Kustomization
just kube sync <resource> [ns] [name]  # Force-reconcile hr|ks|gitrepo|ocirepo|es
just kube browse-pvc <ns> <claim>   # Scale down owner, mount PVC in a throwaway pod, scale back up
just kube debug-node <node>         # kubectl debug into a node
just kube prune-pods                # Delete Failed/Pending/Succeeded pods cluster-wide
just kube restore <ns> <app> [previous]  # Manual VolSync restore of a PVC (suspends ks/hr, scales down, restores, resumes)
just kube snapshot                  # Trigger all VolSync ReplicationSources manually
just kube volsync <suspend|resume>  # Suspend/resume the VolSync controller
just kube view-secret <ns> <secret> # View a decoded Secret
```

### FCOS image build

```bash
just fcos build <tag>   # build a new bootc image (date-based tag, e.g. 2026.12.0)
just fcos push <tag>    # push it to the registry
just fcos install       # local-only path used for initial node bring-up (not available in CI — chicken/egg)
```

`kubernetes/mod.just`'s private `render-local-ks` recipe uses `flux-local` (via Docker) to render a Flux Kustomization the way Flux itself would, for `apply-ks`/`delete-ks`.

## 4. Key patterns

### App directory layout

`kubernetes/apps/<group>/<app>/`:

```
kubernetes/apps/<group>/<app>/
├── ks.yaml              # Flux Kustomization: metadata.namespace=<group>,
│                         # spec.targetNamespace=<namespace the app deploys into>,
│                         # spec.path=./kubernetes/apps/<group>/<app>/app
└── app/
    ├── kustomization.yaml
    ├── helmrelease.yaml
    ├── ocirepository.yaml or helmrepository.yaml
    ├── httproute.yaml        # only for non-app-template charts (see below)
    └── externalsecret.yaml   # only if the app needs secrets
```

Each `<group>` also has a `namespace.yaml` (with `kustomize.toolkit.fluxcd.io/prune: disabled`) and a `kustomization.yaml` with `namespace: <group>` and a `resources:` list of `./namespace.yaml` followed by every app's `./<app>/ks.yaml`. Add a new app by creating its directory and appending its `ks.yaml` to that list.

### HelmRelease shapes — two patterns coexist

1. **bjw-s app-template** (default for most regular apps, reach for this first). `OCIRepository` pointed at `oci://ghcr.io/bjw-s-labs/helm/app-template`; `HelmRelease` uses `chartRef`. `values.route.<name>` auto-generates the HTTPRoute — no hand-written `httproute.yaml` needed. Use whenever the app is "just a container" with no native chart worth fighting, or no chart at all. Example: `kubernetes/apps/default/actual-budget/`.
2. **Native/foreign chart** (the app ships its own chart). Only reach for this when the upstream chart does real work you don't want to reimplement (CRDs, an operator, StatefulSet sharding — e.g. Agones, Gameplane). Prefer `OCIRepository` + `chartRef` when the chart is published as an OCI artifact (Renovate-friendly, tracked as a `docker` datasource) — e.g. `kubernetes/apps/games/gameplane/`; fall back to `HelmRepository` + `chart.spec.version` for classic chart repos — e.g. `kubernetes/apps/games/agones/`. These don't generate a Gateway API route — write `httproute.yaml` by hand against whatever Service the chart creates.

Check `kubernetes/apps/<group>/` for a sibling app first — if one in the same group already uses one pattern for a similar kind of app, match it rather than introducing a second style into the same namespace without reason.

### Ingress / Gateway API

Gateway API via Envoy Gateway only — there is no ingress-nginx and no `kind: Ingress` anywhere in this repo. Two shared `Gateway`s in `kubernetes/apps/network/envoy-gateway/app/`: `envoy-internal` (internal only) and `envoy-external` (internet-exposed). Both terminate TLS with one shared wildcard cert (cert-manager + Cloudflare DNS-01) — apps never need their own cert-manager annotations. An app just adds:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <app>
spec:
  hostnames:
    - <app>.${SECRET_DOMAIN}
  parentRefs:
    - name: envoy-internal   # or envoy-external, or both
      namespace: network
      sectionName: https
  rules:
    - backendRefs:
        - name: <service>
          port: <port>
```

Default to `envoy-internal` only for anything with admin/privileged capabilities; add `envoy-external` only when the app is meant to be public. **The internal-vs-external decision is always a question for the user — never default it silently**, even when this rule points one way, whenever the app handles anything sensitive (password managers, admin panels, personal data). Frame it as a concrete tradeoff: "reachable from anywhere" vs. "only on the home network/VPN." For something low-stakes and clearly meant to be public (a status page, a public blog) it's fine to proceed with `envoy-external` and just say so.

For an app that needs more than one backend port behind the same hostname (websockets, gRPC, a separate API path), use multiple `rules` — one with `matches.path` for the specific path(s), one with no `matches` as the catch-all default. Worked example, Netbird's gRPC split (`kubernetes/apps/network/netbird/app/helmrelease.yaml`):

```yaml
route:
  app:
    hostnames:
      - "{{ .Release.Name }}.${SECRET_DOMAIN}"
    parentRefs: [...]
    rules:
      - name: grpc
        matches:
          - path: { type: PathPrefix, value: /signalexchange.SignalExchange/ }
        backendRefs:
          - identifier: server
            port: grpc
      - name: backend          # catch-all — no `matches`, falls through to this
        backendRefs:
          - identifier: server
            port: http
```

### Secrets

External Secrets Operator + 1Password Connect for all app secrets:

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
spec:
  secretStoreRef: { kind: ClusterSecretStore, name: onepassword-connect }
  dataFrom:
    - extract: { key: <1Password item name> }
```

Two shapes, pick based on how many keys the app needs:

- **One or two env vars** (e.g. an admin token): template them directly and reference with `valueFrom.secretKeyRef` on the specific env var.
- **Several related secrets** (JWT secret, session secret, API keys): target a single `<app>-secret` Secret and consume the whole thing with `envFrom.secretRef`. Match the `<app>-secret` naming convention other apps use (e.g. `patchmon-secret`).

Either way, `dataFrom.extract.key` names the 1Password item — tell the user what item name and fields to create if they don't already exist; don't invent values yourself for anything security-sensitive (admin tokens, API keys).

### Storage

Rook-Ceph provides `ceph-block` (RBD, RWO); set `storageClassName: ceph-block` explicitly on hand-declared PVCs. app-template apps typically use `persistence.<name>.existingClaim: "{{ .Release.Name }}"` combined with the `components/kopiur/backup` component instead of declaring the PVC directly.

Default to the simple path: a local PVC via `components/kopiur/backup`, SQLite (or whatever file-backed store the app defaults to) on `/data` — this is what most single-user selfhosted apps in this repo do. Reach for the shared CloudNativePG cluster instead (`components/postgres/{cert,pass}`) when the app explicitly recommends/requires Postgres for anything beyond trivial use, or a sibling app of the same kind already does (check `grep -rl "components/postgres" kubernetes/apps/` for current examples before copying).

If using `kopiur/backup`, set `KOPIUR_CAPACITY` in the `ks.yaml`'s `postBuild.substitute` in **5Gi increments** — the shared default is `5Gi`; only go bigger for apps with genuinely large libraries, and don't leave a copy-pasted tiny override (`1Gi`) on an app that will exceed it.

### Database

One shared CloudNativePG cluster (`postgres`, namespace `databases`) plus a pooler Service; apps do not run their own CNPG `Cluster`. The `components/postgres/{base,cert,pass}` Kustomize components provision a per-app `Database`/`DatabaseRole` and a `<app>-postgres` secret (`url`/`dsn` keys) declaratively. `components/postgres/cert` gives client-cert (mTLS) auth — no separate password secret, the HelmRelease mounts `postgres-<app>-cert` and connects via `pooler-rw.databases.svc`. `components/postgres/pass` gives a generated password synced to a `<app>-postgres` secret instead. Pick `cert` unless the app's driver can't do client certs. Either way the `ks.yaml` needs `dependsOn: [{name: cloudnative-pg-cluster, namespace: databases}]` and the component via `spec.components`.

### Backups

`kopiur` (namespace `kopiur-system`) via the `components/kopiur/backup` Kustomize component, wired for app-template's `persistence.<name>.existingClaim` pattern; VolSync also runs cluster-wide for PVC replication/snapshots (see `just kube restore` / `just kube snapshot`).

### Game servers

`kubernetes/apps/games/` — Agones manages `Fleet`/`GameServer` objects in the `games` namespace (`gameservers.namespaces: [games]`). Raw UDP/TCP game traffic uses `type: LoadBalancer` Services with Cilium LB-IPAM annotations (`lbipam.cilium.io/ips: <ip>`) — this bypasses Gateway API entirely, which is HTTP(S)-only. Gameplane's control plane (operator/api/web) also runs in `games`, but its own `GameServer` CRD workloads land in a separate `gameplane-games` namespace (`values.gamesNamespace`) so its default-deny `NetworkPolicies` don't affect Agones-managed pods sharing `games`.

### File conventions

- Every manifest starts with `---` followed by a `# yaml-language-server: $schema=...` comment pinning the resource's JSON schema (mostly `kubernetes-schemas.pages.dev`, some `k8s-schemas.home-operations.com`, and app-template HelmReleases use the bjw-s chart's own schema). Match whichever the nearest existing file in the same group uses.
- No repo-enforced field-ordering convention beyond following the style of neighboring files — match the nearest existing example rather than inventing a new layout.
- **Avoid YAML anchors/aliases** (`&anchor`/`*alias`) in new manifests — write values out literally, even when it duplicates a value (e.g. a probe block or a port number referenced twice). Some older files (Radicale, Mitra, Patchmon) still use them heavily; don't propagate the pattern into new ones.

## 5. Skills for this repo

These are packaged Claude Code skills (plugin `llm-skills`, source at `~/Git/Personal/llm-skills/homelab/` and `~/Git/Personal/llm-skills/skills/` on the maintainer's machine). If your agent harness can load Claude Code skills, they'll surface automatically by description. If it can't (a different tool, a fresh environment), **read the referenced `SKILL.md` file directly before doing that task** — each one encodes hard-won, repo-specific procedure and failure modes that aren't obvious from the manifests alone, and the condensed summaries below exist to make this file still useful without that file in hand.

### `app-deployment` — scaffolding a new app

Trigger: "deploy X", "add X to the cluster", "set up X in the `<group>` namespace". Full workflow:

1. **Place it in the right group** — pick the group that matches what the app *is*, not just where something similar lives. Ask if genuinely unsure.
2. **Pick the HelmRelease shape** — app-template by default; native/foreign chart only when justified (§4). Match a sibling app in the same group if one already exists.
3. **Resolve and pin the image** to `tag@sha256:<digest>` — every image in this repo is pinned this way so Renovate can track updates against the digest. Resolve both pieces (latest release tag via the GitHub releases API if the project tags releases; digest via the GHCR/Docker Hub manifest API), and sanity-check the digest is 64 hex chars before writing it down.
4. **Decide storage** per §4's storage/database rules.
5. **Wire secrets** per §4's secrets rules — don't invent security-sensitive values yourself.
6. **Build the route** — standard app-template `values.route.<name>` or hand-written `httproute.yaml`; **always** build hostnames with `${SECRET_DOMAIN}`, never a literal domain. The internal-vs-external exposure decision is always a question for the user (§4).
7. **Match surrounding file conventions** (§4) — schema header, no YAML anchors.
8. **Validate** with `kubectl kustomize` before calling it done (§8).
9. **Hand it back** — summarize what was created, what decisions were made and why, and anything the user needs to do first (1Password item, hostname choice). **Never commit the scaffold unless the user explicitly asks** — build, validate, and hand back for review.

### `app-namespace-migration` — moving an app between groups

Trigger: "move X into the `home` namespace", "this app is in the wrong group". Two independent halves:

1. **The Flux-wiring move (mechanical, low-risk):** `git mv kubernetes/apps/<old-group>/<app> kubernetes/apps/<new-group>/<app>`; update the moved `ks.yaml`'s `metadata.namespace`/`spec.targetNamespace`/`spec.path`; remove it from the old group's `kustomization.yaml` resources list and add it (alphabetically) to the new group's. Validate with `kubectl kustomize` on both groups and the app itself before doing anything else — but **don't commit yet** if storage is involved.
2. **The storage question (the dangerous part):** check whether the app has a PVC at all. No PVC → nothing further, ship the wiring move alone. CloudNativePG-backed → data lives in the shared `postgres` cluster, not the app's namespace — just confirm `postBuild.substitute` POSTGRES_* values carry over. **kopiur-backed local PVC** (the common case) is the one that can silently destroy data:
   - **Why it's dangerous:** pushing the wiring move alone makes Flux prune the old group's Kustomization, including the PVC — and Rook-Ceph's default `ceph-block` reclaim policy is `Delete`, so the underlying RBD image is destroyed. The new group's Kustomization then provisions a brand-new *empty* PVC. This is not reversible after the fact.
   - **Default method: direct PV rebind** (zero-copy). Before committing/pushing anything: pause kopiur cluster-wide (`kubectl -n kopiur-system scale deployment kopiur-controller --replicas=0` — **must resume after**, an unrelated app's backup mover has actually claimed a freed PV mid-migration in this cluster before); suspend the old app's Kustomization/HelmRelease; scale it to 0 and wait for the pod to release the volume; flip the PV's `reclaimPolicy` to `Retain` *before* touching the PVC; delete the old PVC; **pre-target** the freed PV's `claimRef` at the exact new namespace/name (merge patch with explicit `null`s for `uid`/`resourceVersion` — never just clear `claimRef`, that puts it in the general `Available` pool for anything to claim); add a Flux Kustomization patch injecting `spec.volumeName: <pv>` onto the new PVC, **targeted by `kind: PersistentVolumeClaim` only** (not `name` — the kopiur component's PVC is still literally named `${APP}` at patch time, before `postBuild.substitute` runs, so a name-target patch silently no-ops); validate the patch lands via a throwaway scratch kustomization that mimics Flux's component composition; only then commit/push; verify the new PVC binds `Bound` against the expected PV and the app's actual data is present (not just that the pod started); resume kopiur; remove the one-time `volumeName` patch once confirmed bound (safe — `kustomize-controller` never owns that field once bound, ownership transfers to `kube-controller-manager`).
   - **Fallback: `pv-migrate`/rsync** when the volume is RWX, needs old/new to coexist for verification, or is too precious for a zero-copy rebind.
   - **Mandatory old-namespace cleanup afterward — not optional tidying.** A suspended Kustomization/HelmRelease's cascade-delete doesn't reliably fire when its parent later prunes it, orphaning the old `HTTPRoute` (which has caused real production 503s — Envoy Gateway can route to the *older* of two HTTPRoutes claiming the same hostname, even though the old one's Deployment is scaled to 0), `Deployment`/`Service`/`ReplicaSet` (tracked only by Helm's release-secret bookkeeping, not `ownerReferences` — check and delete by hand), the kopiur `SnapshotPolicy`/`SnapshotSchedule`, `ExternalSecret`/`OCIRepository`, and (for Postgres-cert apps) the old `${app}-db` child Kustomization.
   - **If the raw PV is gone or unsafe to touch:** restore from kopiur's own snapshot history via a hand-built `Restore` CR using `source.identity` (hostname = old namespace, not `source.fromPolicy.namespace`, which has resolved to no-match in practice) — verify `status.claims.<pvc>.resolved.resolution: Snapshot` before trusting it, since the populator only fires once per PVC UID.

### `kopiur-healthcheck` — backup system health

Trigger: "check the backups", "is kopiur healthy", "why did my snapshot fail", "any stuck backups". Snapshotting itself is safe to check/run any time — doesn't require pausing the owning app (that's a separate, bigger action needing its own explicit instruction).

1. **Run the sweep, cheapest first:** `kubectl kopiur doctor` (pass/fail checklist — note it reports failures from a rolling 24h lookback, so a `FAIL` can already be fixed; read the actual failure list, not just the exit code), `kubectl kopiur status`, `kubectl get clusterrepository -A -o wide`, then pull every condition off each `ClusterRepository` directly (the one-line `PHASE` column hides almost everything) and check `lastTransitionTime` against current time for stuck objects.
2. **Known failure modes:**
   - **Stuck discovery Job / unreadable ConfigMap** (repo stuck `Initializing`, `<repo>-discovery` ConfigMap has 0 data keys) — large catalog exceeds the 1MiB ConfigMap limit (upstream kopiur issue #237). Fix: delete **both** the Job and ConfigMap together (`kubectl delete job/configmap <repo>-discovery -n kopiur-system`) — deleting only the ConfigMap does nothing, RBAC only allows `patch` not `create`. Can recur under a large burst of manual snapshots.
   - **`IndexBlobHealth: TooManyIndexBlobs`** → cache PVCs fill → `no space left on device` on mover pods. Confirm no maintenance Job is already running (`kubectl get job -n kopiur-system | grep mf-`), then `kubectl kopiur maintenance run --repository <repo> --repository-kind cluster-repository --full --wait --timeout 15m` — this touches a shared repository every app's backups use, so give the user a heads-up first.
   - **Undersized `KOPIUR_CAPACITY` override** (same symptom as above) — `grep -rn KOPIUR_CAPACITY kubernetes/apps/`, compare against the 5Gi default; a stray `1Gi` on anything non-trivial is the smell to chase.
   - **Isolated transient `RepositoryUnavailable` during a burst** — don't over-diagnose a single failure surrounded by many successes; retry once the batch settles.
   - **Orphaned Snapshot stuck terminating against a deleted repository** — harmless backlog noise, not worth proactively fixing, but name it so it isn't mistaken for a live issue.
3. **Full manual/pinned snapshot batch** (e.g. before a cutover): enumerate every `SnapshotPolicy`, fire `kubectl kopiur snapshot now -n <ns> --policy <policy> --name "<policy>-cutover-<ts>" --pin --tag "reason=<why>"` for each in parallel, then verify the *actual* object count matches `policies × repositories` (a parallel burst can silently drop a request) and poll until every created Snapshot reaches a terminal phase before reporting a true final tally (succeeded/failed/which apps) — not just "done."

### `renovate-pr-triage` — clearing the dependency-update PR backlog

Trigger: "review the PRs", "clear the Renovate backlog", "merge the safe ones", "check for breaking changes" — even without saying "Renovate". This merges real PRs into a production GitOps repo and can trigger real cluster changes — batch merges of routine PRs are fine without pausing after each, but anything touching cluster state beyond Flux's own reconciliation gets a heads-up first.

1. **Enumerate every open PR** via `forgejo-mcp` (`list_repo_pull_requests`, owner `Homelab`, repo `Home-Ops`) — delegate large paginated reads to a subagent to keep raw JSON out of context. Re-run fresh any time real time has passed; Renovate runs daily.
2. **Categorize** on conventional-commits `!` in the title (`feat(container)!: ...`) — breaking needs individual research regardless of `mergeable` status; no `!` is routine/batch-mergeable, but still worth a second look for anything recognized as shared infra.
3. **Research each breaking PR** — pull the PR body (Renovate's rendered release notes) and issue comments (bot caution comments live there, not the body); grep for `breaking`, `backup`, `migrat`, `deprecat`, `minimum`, `warning`, `attention`, `advise`, `discourage`, `cannot downgrade`. Classify as **Clean** (fold into routine batch), **R** (needs a named pre- or post-merge action), or **H** (hold — upstream explicitly advises against upgrading; don't remove someone else's hold without checking first). Present as a table (PR | package/title | exception), kept updated across the conversation but re-verified against a fresh PR list each time.
4. **Merge the clean batch** via `merge_pull_request` (`style="merge"`, `delete_branch_after_merge=true`). A transient `HTTP 405` is almost always concurrency — retry once; check `mergeable`/`updated_at` to tell a real conflict from Forgejo's own state being wedged. Cross-check `git log origin/main` against the targeted PR numbers after each batch — Forgejo's own "merged" bookkeeping can desync.
5. **Validate every merge actually landed and rolled out — never trust a top-line status alone.** Compare the *running pod's* image (`status.containerStatuses[].image`) against the bumped digest, not just `Kustomization`/`HelmRelease` `Ready: True` (both can be stale-true while the rollout is still pending). Check `creationTimestamp`/restart count, and watch for a PVC stuck on volume mount (`FailedMount`/`FailedAttachVolume`, or a stale Ceph RBD watcher lock).
6. **Known infra fallout by category — "merge, then verify," not "merge and move on":** CloudNativePG/shared-database image bumps trigger a rolling restart/failover of the shared `postgres` cluster (transient DB-auth failures cluster-wide); CNPG *extension*-image bumps (postgis, timescaledb) update the on-disk library but not each database's installed `extversion` — timescaledb self-heals via a 15-min CronJob, **postgis has no such job** and needs `ALTER EXTENSION postgis UPDATE` run by hand per database (a real production write — heads-up first); CRD-owning operator bumps can break `dependsOn` chains across unrelated Kustomizations; Forgejo's own bumps restart the git host mid-merge-spree (expect brief 502s, confirm `kubectl rollout status deployment/forgejo -n forgejo`); bot-mitigation proxy bumps (anubis) cause brief 503s.
7. **Post-merge for R-flagged immutable-field PRs:** force a Flux reconcile (`reconcile.fluxcd.io/requestedAt`/`forceAt` annotations on the GitRepository and the specific Kustomization, plus the OCIRepository if chart-sourced), check the HelmRelease's own `Ready` condition (not just the Kustomization's), and don't assume a stuck HelmRelease is caused by the PR just merged without checking the failure message's timestamp/chart version first.
8. **If Forgejo's merge API starts failing broadly** — diagnose in order: is the Forgejo pod itself restarting vs. just the proxy in front of it; check logs for DB connectivity errors (points at the CNPG scenario above); confirm PRs are actually stuck (`updated_at` frozen) vs. transiently slow; `kubectl rollout restart deployment/forgejo -n forgejo` if genuinely wedged and the DB is healthy (heads-up first) — never reach for `force_merge: true` to bypass merge gates.
9. **Wrap-up:** re-fetch the open-PR list before declaring the backlog clear; give a final status split into merged / held / needs-human-judgment (R, with the pending action named) / superseded-and-stale.

### Generic skills also relevant here

Not homelab-specific, but used often in this repo: `code-review` / `simplify` before calling a manifest change done; `ship-local` (`/ship`) or `steward` (`/steward`) to push, open, and watch a PR through to merge — **user-invoked only, never call these yourself**; `eval-builder` if tuning how code review behaves on this repo's history.

## 6. CI — Forgejo Actions (`.forgejo/workflows/`)

There is no pre-commit config or CI lint workflow in this repo — these four workflows build/push/pull images, they don't lint manifests.

| Workflow | Trigger | Does |
|---|---|---|
| `renovate.yaml` | push to `.renovaterc.json5`, daily cron (3AM), manual | Runs Renovate itself (`RENOVATE_PLATFORM=forgejo`, autodiscovers this repo). `RENOVATE_ALLOWED_COMMANDS` is set here (not in repo config — it's global-only) to permit the agones CRD-regen `postUpgradeTask`. |
| `flux-oci-push.yaml` | push to `main` touching `kubernetes/**` or `.sourceignore`, manual | Pushes the repo as a Flux OCI artifact to both Forgejo's own registry and an external `apoci` registry, signs it with cosign, then triggers Flux reconciliation via webhook. This is how Flux actually picks up `main` — not a raw git pull. |
| `fcos-image.yaml` | push to `fcos/**`, weekly cron, manual | Day-2 FCOS bootc image builds — runs `just fcos build`/`push` so CI and local builds share one source of truth. Computes a date-based tag (`YYYY.MM.N`). Can't be part of initial node bring-up (chicken/egg — Forgejo itself runs on the cluster this builds images for); that path uses `just fcos install` locally instead. |
| `image-pull.yaml` | PR touching `kubernetes/**` | Diffs changed manifests for image references (via `flate`) and pre-pulls each one on self-hosted `images` runners via `crictl` — catches a bad/unreachable image reference before merge. |

## 7. Renovate (`.renovaterc.json5`)

Extends `home-operations/renovate-presets` (pinned `12.0.0`) plus its `cnpg` and `grafanaDashboards` app presets, `:semanticCommits`, America/New_York timezone. Auto-discovers `HelmRelease`/`HelmRepository`/`OCIRepository` with no extra config as long as the shapes in §4 are followed. Key local rules:

- **Automerge:** digest bumps for `home-operations/*` images, weekly minor/patch for `kube-prometheus-stack` (Mondays before 6am), GitHub Actions (minor/patch/digest, 3-day minimum release age), trusted GitHub Actions, Grafana dashboards, and Renovate preset updates themselves.
- **Grouped packages:** actions-runner-controller, cert-manager, Cilium, CoreDNS, External Secrets Operator, flux-operator, Intel Device Plugins, kubernetes (core components), rook-ceph, Spegel.
- **Deliberate holds** (don't un-hold without checking why first): `rtlamr2mqtt`'s cronjob kubectl pinned to k8s v1.37.x, Rook-Ceph at v1.19.x, Fedora bootc base at 44 (stable), Gotenberg at v8 (until paperless-ngx supports v9), CloudNativePG operand image at PostgreSQL 18 (until vchord-scratch and timescaledb-oss publish PG19 builds).
- **Custom `postUpgradeTasks`:** agones chart bumps regenerate vendored CRDs (`Scripts/Renovate/regen-agones-crds.sh`, allowed via `RENOVATE_ALLOWED_COMMANDS` in the workflow — see §6), CDI operator image bumps regenerate its vendored manifest (`Scripts/Renovate/regen-cdi-manifests.sh`).

Use the `renovate-pr-triage` skill (§5) to actually work the backlog this produces.

## 8. Validation checklist before calling any change done

```bash
kubectl kustomize kubernetes/apps/<group>/<app>/app      # one app
kubectl kustomize kubernetes/apps/<group>                 # whole group, after wiring ks.yaml in
```

Both must build cleanly — this catches malformed YAML, bad component refs, missing resources. It does **not** catch a wrong 1Password item name or a bad image digest; call those out explicitly rather than implying validation covered everything. There's no pre-commit hook or lint CI to catch the rest (`image-pull.yaml`, §6, only pre-pulls images on a PR). For anything deployed via a doc-style runbook elsewhere, make sure commands still match the files actually being installed (path, mode bits, unit names) — not generally applicable here since this repo has no such runbook, but keep in mind if one gets added.

## 9. Memory — standing notes (`memory/`)

Git-tracked, separate from any AI tool's own global memory store. Check these before proposing a pattern they explicitly rule out:

- `feedback_yaml_anchors.md` — no `&anchor`/`*alias` in manifests, ever (see §4).
- `feedback_apiserver_vip.md` — don't add kube-vip or any apiserver VIP/LB; the pattern here is a manual kubeconfig swap + Cilium BGP.

## 10. Operating principles

- **Never commit a scaffold or a destructive cluster action without being asked.** Build, validate, and hand back for review by default.
- **Ask, don't default, on the internal-vs-external exposure call** for anything handling sensitive data (admin panels, password managers, personal data) — frame it as "reachable from anywhere" vs. "home network/VPN only."
- **A single-app, additive, reversible action** (resize one cache PVC, retry one snapshot, merge a routine PR) is fine to just do. **A cluster-wide or hard-to-reverse action** (pausing kopiur cluster-wide, running repository maintenance, restarting Forgejo, deleting a discovery Job) gets a quick heads-up to the user first, unless they've already said to just handle this category of thing.
- **Never trust a top-line "Ready" status alone.** Confirm the live pod's actual image/behavior, not just the `Kustomization`/`HelmRelease` condition — stale-true reads have caused real misdiagnoses in this cluster.
- **Validate with `kubectl kustomize` before calling anything done** (§8), and say explicitly what validation did *not* cover.
