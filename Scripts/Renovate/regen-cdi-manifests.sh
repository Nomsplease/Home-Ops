#!/usr/bin/env bash
# Regenerates manifests.yaml from CDI's release; run on image bump via Renovate.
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
