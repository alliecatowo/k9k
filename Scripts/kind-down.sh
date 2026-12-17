#!/bin/sh
# Destroys the disposable local Kind cluster and cleans up isolated state under
# .local/kind-test/ without touching ~/.kube/config.
# Usage: Scripts/kind-down.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-down.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

# Validate existing kubeconfig files before any deletion or Kind invocation so
# tampered, remote, or symlinked targets are rejected.
if [ -e "$K9K_KIND_KUBECONFIG" ] || [ -L "$K9K_KIND_KUBECONFIG" ]; then
  k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"
fi
if [ -e "$K9K_KIND_PERSONAS_KUBECONFIG" ] || [ -L "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  k9k_assert_regular_non_symlink "$K9K_KIND_PERSONAS_KUBECONFIG" "K9K_KIND_PERSONAS_KUBECONFIG"
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would destroy disposable Kind cluster:"
  echo "  cluster:    $K9K_KIND_CLUSTER"
  echo "  kubeconfig: $K9K_KIND_KUBECONFIG"
  echo "  state dir:  $K9K_KIND_DIR (~/.kube/config untouched)"
  exit 0
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "kind is required. Install it or run 'mise install'." >&2
  exit 1
fi

existing_clusters=$(env -u KUBECONFIG kind get clusters)
if printf '%s\n' "$existing_clusters" | grep -Fxq "$K9K_KIND_CLUSTER"; then
  env -u KUBECONFIG kind delete cluster \
    --name "$K9K_KIND_CLUSTER" \
    --kubeconfig "$K9K_KIND_KUBECONFIG"
fi

rm -f "$K9K_KIND_KUBECONFIG" "$K9K_KIND_PERSONAS_KUBECONFIG"
rm -rf "$K9K_KIND_DIR"
echo "Destroyed disposable Kind cluster '$K9K_KIND_CLUSTER' and removed $K9K_KIND_DIR."
