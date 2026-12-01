#!/usr/bin/env bash
# Regenerates kubernetes/apps/virtualization/cdi/app/manifests.yaml from CDI's
# official release manifest for the given cdi-operator version. Strips the
# leading `Namespace` object and every literal `namespace: cdi` field on the
# RBAC objects, since this repo relies on Flux's targetNamespace instead of a
# hardcoded namespace — left in place, the Namespace object is cluster-scoped
# (targetNamespace doesn't touch it) and Flux would create/own a stray `cdi`
# namespace alongside the real `virtualization` one.
#
# Invoked by Renovate's postUpgradeTask on every cdi-operator image bump —
# see .renovaterc.json5. Previously this file was hand-vendored and drifted
# from the pinned image tag (RBAC/env vars stayed on v1.65.0 while the
# Deployment's image moved to v1.66.1), which left cdi-operator unable to
# reconcile at all; this script closes that gap the same way
# regen-agones-crds.sh does for Agones' CRDs.
set -euo pipefail

VERSION="${1:?usage: regen-cdi-manifests.sh <cdi-operator-version, e.g. v1.66.1>}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="$REPO_ROOT/kubernetes/apps/virtualization/cdi/app/manifests.yaml"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

URL="https://github.com/kubevirt/containerized-data-importer/releases/download/${VERSION}/cdi-operator.yaml"
raw="$WORKDIR/raw.yaml"
curl -fsSL -o "$raw" "$URL"

if ! grep -q "^kind: CustomResourceDefinition" "$raw"; then
  echo "ERROR: no CustomResourceDefinition found in downloaded manifest ($URL)" >&2
  exit 1
fi

first_separator="$(grep -n -m1 '^---$' "$raw" | cut -d: -f1)"
if [[ -z "$first_separator" ]]; then
  echo "ERROR: no '---' document separator found in downloaded manifest ($URL)" >&2
  exit 1
fi

cleaned="$WORKDIR/cleaned.yaml"
tail -n +"$first_separator" "$raw" | sed -E '/^  namespace: cdi$/d' >"$cleaned"

if grep -q "^kind: Namespace" "$cleaned"; then
  echo "ERROR: cleaned manifest still contains a Namespace object" >&2
  exit 1
fi

if grep -qE '^  namespace: cdi$' "$cleaned"; then
  echo "ERROR: cleaned manifest still contains a literal 'namespace: cdi' field" >&2
  exit 1
fi

cp "$cleaned" "$OUT"

echo "Wrote $(wc -l <"$OUT") lines to $OUT for cdi-operator ${VERSION}"
