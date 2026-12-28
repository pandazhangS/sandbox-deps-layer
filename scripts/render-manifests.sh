#!/usr/bin/env bash
# Regenerate manifests/configmap.yaml and manifests/allowlist-configmap.yaml.
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
if command -v kubectl >/dev/null 2>&1; then
  kubectl create configmap sandbox-deps-layer-script \
    --namespace sandbox-deps-layer \
    --from-file=mount-layer.sh="$ROOT_DIR/scripts/mount-layer.sh" \
    --dry-run=client -o yaml > "$ROOT_DIR/manifests/configmap.yaml"
  echo "wrote $ROOT_DIR/manifests/configmap.yaml"
  kubectl create configmap sandbox-deps-layer-allowlist \
    --namespace sandbox-deps-layer \
    --from-file=ALLOWLIST="$ROOT_DIR/config/allowlist.txt" \
    --dry-run=client -o yaml > "$ROOT_DIR/manifests/allowlist-configmap.yaml"
  echo "wrote $ROOT_DIR/manifests/allowlist-configmap.yaml"
else
  echo "kubectl is required to render manifests" >&2
  exit 1
fi
