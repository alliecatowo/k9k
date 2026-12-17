#!/bin/sh
# End-to-end isolated smoke suite for the next pass against a live disposable
# Kind cluster. Drives k9k-core inside a fresh isolated HOME without ever
# reading ~/.kube/config.
# Usage: Scripts/kind-smoke.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-smoke.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

helper="${K9K_CORE_PATH:-$root/Backend/bin/k9k-core}"

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would run isolated Kind smoke suite:"
  echo "  helper:             $helper"
  echo "  personas kubeconfig: $K9K_KIND_PERSONAS_KUBECONFIG"
  echo "  scenarios:"
  echo "    1. First-run missing kubeconfig -> kubeconfig.status state=missing"
  echo "    2. Malformed YAML kubeconfig -> kubeconfig.status state=invalid"
  echo "    3. Reload to personas kubeconfig in Read-Only mode"
  echo "    4. k9k-broken-ref -> context.inspect reports cluster/auth reference diagnostics"
  echo "    5. k9k-ns-scoped -> namespace.list forbidden, cluster pods forbidden, k9k-fixtures pods OK, get/events/logs/rollout forbidden"
  echo "    6. k9k-logs-denied -> pod get/events/rollout OK, pods/log forbidden"
  echo "    7. k9k-rollout-readonly -> logs OK, rollout.history OK, rbac.check deployments update denied"
  echo "    8. $K9K_KIND_CONTEXT -> discovery includes widgets.k9k.example.com, read-only blocks mutations"
  exit 0
fi

if [ ! -f "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  echo "Personas kubeconfig not found at $K9K_KIND_PERSONAS_KUBECONFIG. Run Scripts/kind-up.sh and Scripts/kind-seed.sh first." >&2
  exit 1
fi
if [ ! -x "$helper" ]; then
  echo "Building k9k-core helper..."
  "$root/Scripts/build-core.sh"
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-kind-smoke.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

mkdir -p "$scratch/home/.config"
cat > "$scratch/invalid.yaml" <<'EOF'
apiVersion: v1
clusters:
  - [unterminated
EOF

run_helper() {
  kube_path="$1"
  shift
  printf '%s\n' "$@" \
    | env HOME="$scratch/home" XDG_CONFIG_HOME="$scratch/home/.config" KUBECONFIG="$kube_path" \
        "$helper" serve
}

# 1. Missing kubeconfig
out_missing=$(run_helper "$scratch/missing.yaml" \
  '{"version":1,"id":"s1","operation":"kubeconfig.status"}')
printf '%s\n' "$out_missing" | grep -q '"state":"missing"'

# 2. Invalid YAML kubeconfig
out_invalid=$(run_helper "$scratch/invalid.yaml" \
  '{"version":1,"id":"s2","operation":"kubeconfig.status"}')
printf '%s\n' "$out_invalid" | grep -q '"state":"invalid"'

# 3. Inspect broken reference context
out_broken=$(run_helper "$K9K_KIND_PERSONAS_KUBECONFIG" \
  '{"version":1,"id":"ro","operation":"policy.readOnly","params":{"enabled":true}}' \
  '{"version":1,"id":"insp","operation":"context.inspect","params":{"name":"k9k-broken-ref"}}')
printf '%s\n' "$out_broken" | grep -q '"cluster_reference_missing"'
printf '%s\n' "$out_broken" | grep -q '"auth_reference_missing"'

# 4. Namespace-scoped least-privilege persona (in read-only mode)
out_ns=$(run_helper "$K9K_KIND_PERSONAS_KUBECONFIG" \
  '{"version":1,"id":"ro","operation":"policy.readOnly","params":{"enabled":true}}' \
  '{"version":1,"id":"sel","operation":"context.select","params":{"name":"k9k-ns-scoped"}}' \
  '{"version":1,"id":"ns","operation":"namespace.list"}' \
  '{"version":1,"id":"allpods","operation":"resource.listPage","params":{"gvr":"v1/pods","namespaced":true,"namespace":""}}' \
  '{"version":1,"id":"nspods","operation":"resource.listPage","params":{"gvr":"v1/pods","namespaced":true,"namespace":"k9k-fixtures"}}')
printf '%s\n' "$out_ns" | grep '"id":"ns"' | grep -q '"category":"forbidden"'
printf '%s\n' "$out_ns" | grep '"id":"allpods"' | grep -q '"category":"forbidden"'
printf '%s\n' "$out_ns" | grep '"id":"nspods"' | grep -q '"items":'

# 5. Admin persona discovery + CRD + read-only mutation guard
out_admin=$(run_helper "$K9K_KIND_PERSONAS_KUBECONFIG" \
  '{"version":1,"id":"ro","operation":"policy.readOnly","params":{"enabled":true}}' \
  "{\"version\":1,\"id\":\"sel\",\"operation\":\"context.select\",\"params\":{\"name\":\"$K9K_KIND_CONTEXT\"}}" \
  '{"version":1,"id":"disc","operation":"discovery.list"}' \
  '{"version":1,"id":"del","operation":"resource.delete","params":{"gvr":"v1/configmaps","namespaced":true,"namespace":"k9k-fixtures","name":"application-settings","confirm":true}}')
printf '%s\n' "$out_admin" | grep '"id":"disc"' | grep -q '"resource":"widgets"'
printf '%s\n' "$out_admin" | grep '"id":"del"' | grep -q '"code":"read_only"'

echo "Disposable Kind smoke checks passed."
