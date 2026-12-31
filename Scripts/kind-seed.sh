#!/bin/sh
# Seeds fixtures, custom resources, and least-privilege RBAC personas strictly
# into the disposable kind-k9k-test context using the isolated loopback
# kubeconfig, then emits an isolated multi-persona kubeconfig for onboarding &
# permission recovery testing.
# Usage: Scripts/kind-seed.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-seed.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

fixtures="$root/TestCluster/fixtures.yaml"
custom_resources="$root/TestCluster/fixtures-custom-resources.yaml"
rbac_fixtures="$root/TestCluster/fixtures-rbac.yaml"
k9k_assert_regular_non_symlink "$fixtures" "fixtures manifest"
k9k_assert_regular_non_symlink "$custom_resources" "custom-resources manifest"
k9k_assert_regular_non_symlink "$rbac_fixtures" "RBAC fixtures manifest"

# Validate existing admin kubeconfig even in --dry-run so tampered, remote,
# proxy, exec-auth, or ambiguous kubeconfigs fail immediately.
if [ -e "$K9K_KIND_KUBECONFIG" ] || [ -L "$K9K_KIND_KUBECONFIG" ]; then
  k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would seed disposable Kind cluster strictly against context '$K9K_KIND_CONTEXT':"
  echo "  kubeconfig: $K9K_KIND_KUBECONFIG"
  echo "  1. kubectl --kubeconfig ... --context $K9K_KIND_CONTEXT apply -f $fixtures"
  echo "  2. kubectl --kubeconfig ... --context $K9K_KIND_CONTEXT wait --for=condition=Established crd/widgets.k9k.example.com --timeout=60s"
  echo "  3. kubectl --kubeconfig ... --context $K9K_KIND_CONTEXT apply -f $custom_resources"
  echo "  4. kubectl --kubeconfig ... --context $K9K_KIND_CONTEXT -n k9k-fixtures patch widget sample-widget --subresource=status"
  echo "  5. kubectl --kubeconfig ... --context $K9K_KIND_CONTEXT apply -f $rbac_fixtures"
  echo "  6. Wait for deployment/web rollout and trigger revision 2 so inactive ReplicaSet history exists"
  echo "  7. Generate and validate isolated multi-persona kubeconfig at $K9K_KIND_PERSONAS_KUBECONFIG ($K9K_KIND_CONTEXT, k9k-ns-scoped, k9k-logs-denied, k9k-rollout-readonly, k9k-broken-ref)"
  exit 0
fi

if [ ! -f "$K9K_KIND_KUBECONFIG" ]; then
  echo "Isolated kubeconfig not found at $K9K_KIND_KUBECONFIG. Run Scripts/kind-up.sh first." >&2
  exit 1
fi
k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl is required. Install it or run 'mise install'." >&2
  exit 1
fi

run_kubectl() {
  env -u KUBECONFIG kubectl --kubeconfig "$K9K_KIND_KUBECONFIG" --context "$K9K_KIND_CONTEXT" "$@"
}

# Verify the target context actually exists in the isolated kubeconfig before writing.
if ! env -u KUBECONFIG kubectl --kubeconfig "$K9K_KIND_KUBECONFIG" config get-contexts -o name | grep -Fxq "$K9K_KIND_CONTEXT"; then
  echo "Context '$K9K_KIND_CONTEXT' not found in $K9K_KIND_KUBECONFIG." >&2
  exit 1
fi

run_kubectl apply -f "$fixtures"
run_kubectl wait --for=condition=Established crd/widgets.k9k.example.com --timeout=60s
run_kubectl apply -f "$custom_resources"
run_kubectl -n k9k-fixtures patch widget sample-widget --subresource=status --type=merge \
  -p '{"status":{"state":"Ready"}}'
run_kubectl apply -f "$rbac_fixtures"

# Wait for initial rollout and create a second revision so Rollout History has
# both an active and an inactive ReplicaSet rollback candidate.
run_kubectl -n k9k-fixtures rollout status deployment/web --timeout=120s
run_kubectl -n k9k-fixtures patch deployment web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"k9k.test/seed-revision":"2"}}}}}'
run_kubectl -n k9k-fixtures rollout status deployment/web --timeout=120s

# Build an isolated multi-persona kubeconfig atomically using short-lived
# ServiceAccount tokens (2h). Never writes to ~/.kube/config or prints tokens.
personas_dir=$(dirname -- "$K9K_KIND_PERSONAS_KUBECONFIG")
mkdir -p "$personas_dir"
chmod 700 "$personas_dir"
umask 077
tmp_personas=$(mktemp "$personas_dir/.kubeconfig-personas.XXXXXX")
cleanup() {
  if [ -n "$tmp_personas" ]; then
    rm -f "$tmp_personas"
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

cp "$K9K_KIND_KUBECONFIG" "$tmp_personas"
chmod 600 "$tmp_personas"

env -u KUBECONFIG kubectl --kubeconfig "$tmp_personas" config set-context "$K9K_KIND_CONTEXT" \
  --namespace=k9k-fixtures >/dev/null

for persona in k9k-ns-scoped k9k-logs-denied k9k-rollout-readonly; do
  token=$(run_kubectl -n k9k-fixtures create token "$persona" --duration=2h)
  # Inject persona token via ENV and Ruby YAML so short-lived tokens never appear in CLI argv.
  PERSONA_TOKEN="$token" ruby -ryaml -e '
    path, persona, admin_context = ARGV
    token = ENV.fetch("PERSONA_TOKEN")
    abort("Refusing empty token for persona #{persona}") if token.strip.empty?
    doc = YAML.safe_load(File.read(path))
    abort("Kubeconfig YAML must be a mapping") unless doc.is_a?(Hash)
    users = Array(doc["users"]).reject { |u| u.is_a?(Hash) && u["name"] == persona }
    users << { "name" => persona, "user" => { "token" => token } }
    contexts = Array(doc["contexts"]).reject { |c| c.is_a?(Hash) && c["name"] == persona }
    contexts << {
      "name" => persona,
      "context" => {
        "cluster" => admin_context,
        "user" => persona,
        "namespace" => "k9k-fixtures",
      },
    }
    doc["users"] = users
    doc["contexts"] = contexts
    File.write(path, YAML.dump(doc))
  ' "$tmp_personas" "$persona" "$K9K_KIND_CONTEXT"
  unset token
done
chmod 600 "$tmp_personas"

# Add a synthetic context with intentionally missing cluster/user references
# so invalid-context onboarding & diagnostics can be exercised reproducibly.
env -u KUBECONFIG kubectl --kubeconfig "$tmp_personas" config set-context k9k-broken-ref \
  --cluster=missing-cluster \
  --user=missing-user \
  --namespace=k9k-fixtures >/dev/null

env -u KUBECONFIG kubectl --kubeconfig "$tmp_personas" config use-context "$K9K_KIND_CONTEXT" >/dev/null

k9k_validate_kubeconfig personas "$tmp_personas"
mv -f "$tmp_personas" "$K9K_KIND_PERSONAS_KUBECONFIG"
tmp_personas=""
chmod 600 "$K9K_KIND_PERSONAS_KUBECONFIG"
k9k_validate_kubeconfig personas "$K9K_KIND_PERSONAS_KUBECONFIG"

echo "Seeded disposable cluster '$K9K_KIND_CLUSTER' (namespace: k9k-fixtures)."
echo "Personas kubeconfig: $K9K_KIND_PERSONAS_KUBECONFIG"
