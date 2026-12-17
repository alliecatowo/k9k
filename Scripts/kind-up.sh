#!/bin/sh
# Creates the disposable local Kind cluster into an isolated kubeconfig file
# under .local/kind-test/ without touching ~/.kube/config.
# Usage: Scripts/kind-up.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-up.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

config_file="$root/TestCluster/kind.yaml"
if [ ! -f "$config_file" ]; then
  echo "Missing kind cluster config: $config_file" >&2
  exit 1
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would create isolated Kind cluster:"
  echo "  cluster:    $K9K_KIND_CLUSTER"
  echo "  context:    $K9K_KIND_CONTEXT"
  echo "  config:     $config_file"
  echo "  kubeconfig: $K9K_KIND_KUBECONFIG (isolated; ~/.kube/config untouched)"
  exit 0
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "kind is required. Install it or run 'mise install'." >&2
  exit 1
fi

mkdir -p "$K9K_KIND_DIR"
chmod 700 "$K9K_KIND_DIR"

if kind get clusters | grep -Fxq "$K9K_KIND_CLUSTER"; then
  echo "Kind cluster '$K9K_KIND_CLUSTER' already exists; exporting isolated kubeconfig to $K9K_KIND_KUBECONFIG"
  kind export kubeconfig --name "$K9K_KIND_CLUSTER" --kubeconfig "$K9K_KIND_KUBECONFIG"
else
  kind create cluster \
    --name "$K9K_KIND_CLUSTER" \
    --config "$config_file" \
    --kubeconfig "$K9K_KIND_KUBECONFIG"
fi

chmod 600 "$K9K_KIND_KUBECONFIG"
echo "Disposable Kind cluster ready."
echo "Isolated kubeconfig: $K9K_KIND_KUBECONFIG"
