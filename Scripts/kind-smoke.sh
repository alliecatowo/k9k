#!/bin/sh
# End-to-end isolated smoke suite against a disposable local Kind cluster.
# Drives k9k-core sequentially with strict request-id matching and timeouts
# inside a fresh isolated HOME (containing a decoy ~/.kube/config) without ever
# reading real user kubeconfigs or printing secrets.
# Usage: Scripts/kind-smoke.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-smoke.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

helper="${K9K_CORE_PATH:-$root/Backend/bin/k9k-core}"
driver="$root/Scripts/kind-smoke-driver.rb"
timeout_sec="${K9K_SMOKE_TIMEOUT:-20}"

case "$timeout_sec" in
  ""|*[!0-9]*)
    echo "K9K_SMOKE_TIMEOUT must be a positive integer number of seconds (got '$timeout_sec')." >&2
    exit 1
    ;;
esac
if [ "$timeout_sec" -le 0 ]; then
  echo "K9K_SMOKE_TIMEOUT must be greater than zero." >&2
  exit 1
fi

k9k_assert_regular_non_symlink "$driver" "kind-smoke driver"

# Validate personas kubeconfig immediately if present, even in --dry-run, so
# symlinked, remote, proxy, exec-auth, or ambiguous configs are rejected early.
if [ -e "$K9K_KIND_PERSONAS_KUBECONFIG" ] || [ -L "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  k9k_validate_kubeconfig personas "$K9K_KIND_PERSONAS_KUBECONFIG"
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would run sequential isolated Kind smoke suite (timeout=${timeout_sec}s per request):"
  echo "  helper:              $helper"
  echo "  driver:              $driver"
  echo "  personas kubeconfig: $K9K_KIND_PERSONAS_KUBECONFIG"
  echo "  scenarios:"
  echo "    1. First-run missing kubeconfig (with decoy isolated ~/.kube/config) -> state=missing, empty context.list"
  echo "    2. Malformed YAML kubeconfig -> kubeconfig.reload state=invalid with diagnostics"
  echo "    3. Enable Read-Only mode & reload disposable personas kubeconfig (5 contexts, zero secret output)"
  echo "    4. k9k-broken-ref -> context.inspect reports cluster_reference_missing & auth_reference_missing"
  echo "    5. k9k-ns-scoped -> namespace/cluster-pods/get/events/logs/rollout forbidden; k9k-fixtures pods & deployments OK"
  echo "    6. k9k-logs-denied -> inspector resource.get/events & rollout.history OK; pods/log forbidden"
  echo "    7. k9k-rollout-readonly -> actual pod logs stream OK, rollout.history OK, rbac.check deployments update denied"
  echo "    8. $K9K_KIND_CONTEXT -> Widget CRD discovery/list OK; read-only blocks mutations on nonexistent sentinel targets"
  exit 0
fi

if [ ! -f "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  echo "Personas kubeconfig not found at $K9K_KIND_PERSONAS_KUBECONFIG. Run Scripts/kind-up.sh and Scripts/kind-seed.sh first." >&2
  exit 1
fi
k9k_validate_kubeconfig personas "$K9K_KIND_PERSONAS_KUBECONFIG"

k9k_assert_regular_non_symlink "$helper" "k9k-core helper"
if [ ! -x "$helper" ]; then
  echo "k9k-core helper is not executable at $helper. Build it first with Scripts/build-core.sh (or set K9K_CORE_PATH)." >&2
  exit 1
fi

umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-kind-smoke.XXXXXX")
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$scratch/home/.config" "$scratch/home/.kube"

# Synthetic decoy ~/.kube/config inside the isolated temporary HOME to prove
# k9k-core never falls back to default user config when explicit KUBECONFIG is missing.
cat > "$scratch/home/.kube/config" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-do-not-read
clusters:
  - name: decoy-cluster
    cluster:
      server: https://198.51.100.99:6443
      certificate-authority-data: ZGVjb3ktY2EtZGF0YS1kby1ub3QtbGVhaw==
users:
  - name: decoy-user
    user:
      token: k9k-decoy-canary-token-do-not-read
contexts:
  - name: decoy-do-not-read
    context:
      cluster: decoy-cluster
      user: decoy-user
EOF
chmod 600 "$scratch/home/.kube/config"

cat > "$scratch/invalid.yaml" <<'EOF'
apiVersion: v1
clusters:
  - [unterminated
EOF
chmod 600 "$scratch/invalid.yaml"

ruby "$driver" \
  --helper "$helper" \
  --personas-kubeconfig "$K9K_KIND_PERSONAS_KUBECONFIG" \
  --missing-kubeconfig "$scratch/missing.yaml" \
  --invalid-kubeconfig "$scratch/invalid.yaml" \
  --isolated-home "$scratch/home" \
  --admin-context "$K9K_KIND_CONTEXT" \
  --timeout "$timeout_sec"
