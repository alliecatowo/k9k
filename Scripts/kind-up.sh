#!/bin/sh
# Creates a fresh disposable local Kind cluster into an isolated kubeconfig file
# under .local/kind-test/ without touching ~/.kube/config.
# Refuses to reuse an existing Kind cluster or overwrite stale kubeconfig files.
# Usage: Scripts/kind-up.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-up.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

config_file="${K9K_KIND_CONFIG:-$root/TestCluster/kind.yaml}"
k9k_validate_kind_config "$config_file"

# If kubeconfig files already exist, validate them immediately so symlinked or
# hostile files fail even in --dry-run, and refuse reuse in non-dry-run mode.
if [ -e "$K9K_KIND_KUBECONFIG" ] || [ -L "$K9K_KIND_KUBECONFIG" ]; then
  k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"
fi
if [ -e "$K9K_KIND_PERSONAS_KUBECONFIG" ] || [ -L "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  k9k_validate_kubeconfig personas "$K9K_KIND_PERSONAS_KUBECONFIG"
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would create fresh isolated Kind cluster (refuses existing cluster reuse):"
  echo "  cluster:    $K9K_KIND_CLUSTER"
  echo "  context:    $K9K_KIND_CONTEXT"
  echo "  config:     $config_file"
  echo "  kubeconfig: $K9K_KIND_KUBECONFIG (isolated; ~/.kube/config untouched)"
  exit 0
fi

if [ -e "$K9K_KIND_KUBECONFIG" ] || [ -e "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  echo "Refusing to reuse or overwrite existing isolated kubeconfig files under $K9K_KIND_DIR. Run Scripts/kind-down.sh first." >&2
  exit 1
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "kind is required. Install it or run 'mise install'." >&2
  exit 1
fi

existing_clusters=$(env -u KUBECONFIG kind get clusters)
if printf '%s\n' "$existing_clusters" | grep -Fxq "$K9K_KIND_CLUSTER"; then
  echo "Refusing to reuse existing Kind cluster '$K9K_KIND_CLUSTER'. Run Scripts/kind-down.sh first to create a clean disposable cluster." >&2
  exit 1
fi

mkdir -p "$K9K_KIND_DIR" "$(dirname -- "$K9K_KIND_KUBECONFIG")"
chmod 700 "$K9K_KIND_DIR"
k9k_assert_safe_kind_env

kind_dir_marker="$K9K_KIND_DIR/.k9k-kind-dir"
if [ -L "$kind_dir_marker" ]; then
  echo "Refusing symlinked marker file at $kind_dir_marker." >&2
  exit 1
fi
printf 'K9k disposable Kind state directory (%s)\n' "$K9K_KIND_CLUSTER" > "$kind_dir_marker"
chmod 600 "$kind_dir_marker"

created_kubeconfig_pending=false
cleanup_partial_kubeconfig() {
  if [ "$created_kubeconfig_pending" = "true" ]; then
    created_kubeconfig_pending=false
    if [ -f "$K9K_KIND_KUBECONFIG" ] && [ ! -L "$K9K_KIND_KUBECONFIG" ]; then
      rm -f "$K9K_KIND_KUBECONFIG"
    fi
  fi
}
trap cleanup_partial_kubeconfig EXIT
trap 'cleanup_partial_kubeconfig; exit 129' HUP
trap 'cleanup_partial_kubeconfig; exit 130' INT
trap 'cleanup_partial_kubeconfig; exit 143' TERM

created_kubeconfig_pending=true
env -u KUBECONFIG kind create cluster \
  --name "$K9K_KIND_CLUSTER" \
  --config "$config_file" \
  --kubeconfig "$K9K_KIND_KUBECONFIG"

chmod 600 "$K9K_KIND_KUBECONFIG"
k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"
created_kubeconfig_pending=false

echo "Disposable Kind cluster ready."
echo "Isolated kubeconfig: $K9K_KIND_KUBECONFIG"
