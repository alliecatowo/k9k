#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-onboarding-recovery.XXXXXX")
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" >/dev/null 2>&1 || true
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Optional prebuilt k9k-core override (for example from a qualified K9k.app archive).
core_path=""
if [ -n "${K9K_CORE_PATH:-}" ]; then
  core_path=$(ruby "$root/Scripts/lib/path-guard.rb" validate-executable "$K9K_CORE_PATH" "K9K_CORE_PATH")
fi

# Preserve Go compiler/module caches while strictly isolating HOME, XDG, and KUBECONFIG.
GOMODCACHE=$(go env GOMODCACHE)
GOCACHE=$(go env GOCACHE)
export GOMODCACHE GOCACHE

unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy \
  KUBERNETES_MASTER KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT \
  K9S_CONFIG_DIR
for _k in $(env | awk -F= '$1 ~ /^[Kk][Uu][Bb][Ee][Cc][Tt][Ll]_[A-Za-z0-9_]*$/ { print $1 }'); do
  unset "$_k"
done

iso_home="$scratch/home"
mkdir -p "$iso_home/.kube" "$iso_home/.config"
# Plant a synthetic decoy in isolated HOME/.kube/config to prove disposable
# mode never falls back to default user config.
cat > "$iso_home/.kube/config" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-user-prod
clusters:
  - name: decoy-cluster
    cluster:
      server: https://127.0.0.1:1
users:
  - name: decoy-user
    user:
      token: decoy-secret
contexts:
  - name: decoy-user-prod
    context:
      cluster: decoy-cluster
      user: decoy-user
EOF
chmod 600 "$iso_home/.kube/config"

export HOME="$iso_home"
export XDG_CONFIG_HOME="$iso_home/.config"
export KUBECONFIG=""

# Build real k9k-core helper unless a validated prebuilt K9K_CORE_PATH was provided.
if [ -z "$core_path" ]; then
  (cd "$root/Backend" && go build -p "${K9K_GO_JOBS:-2}" -trimpath -o "$scratch/k9k-core" ./cmd/k9k-core)
  core_path="$scratch/k9k-core"
fi
go build -p "${K9K_GO_JOBS:-2}" -o "$scratch/fake-k8s-server" "$root/IntegrationTests/fake_k8s_server.go"

unreachable_url=$(ruby -rsocket -e 's = TCPServer.new("127.0.0.1", 0); port = s.addr[1]; s.close; puts "https://127.0.0.1:#{port}"')

"$scratch/fake-k8s-server" > "$scratch/server-url.txt" &
server_pid=$!

attempts=0
while [ ! -s "$scratch/server-url.txt" ]; do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    echo "Local fake Kubernetes API server exited unexpectedly" >&2
    exit 1
  fi
  attempts=$((attempts + 1))
  if [ "$attempts" -gt 300 ]; then
    echo "Timed out waiting for local fake Kubernetes API server" >&2
    exit 1
  fi
  sleep 0.05
done
server_url=$(head -n 1 "$scratch/server-url.txt")

export K9K_CORE_PATH="$core_path"
export K9K_TEST_SERVER_URL="$server_url"
export K9K_TEST_UNREACHABLE_URL="$unreachable_url"
export K9K_TEST_SCRATCH="$scratch"

arch=$(uname -m)
target_macos="${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"
xcrun swiftc \
  -swift-version 6 \
  -D K9K_ALLOW_HELPER_OVERRIDE \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos${target_macos}" \
  "$root/K9k/App/AppRuntimeConfiguration.swift" \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/Models/KubeconfigStatusModels.swift" \
  "$root/K9k/Models/SensitiveMetadataRedactor.swift" \
  "$root/K9k/Models/OperationalDiagnostic.swift" \
  "$root/K9k/Models/OnboardingRecoveryPresentation.swift" \
  "$root/K9k/Models/EffectiveRBACModels.swift" \
  "$root/K9k/Models/SavedResourceQuery.swift" \
  "$root/K9k/Models/K9sViewColumns.swift" \
  "$root/K9k/Models/ImageScanConfiguration.swift" \
  "$root/K9k/IPC/CoreClient.swift" \
  "$root/K9k/Features/LogStreamTail.swift" \
  "$root/K9k/Services/PortForwardAttemptCoordinator.swift" \
  "$root/K9k/Services/TerminationObserver.swift" \
  "$root/K9k/Services/ClusterStore.swift" \
  "$root/K9k/Services/ClusterStore+Connection.swift" \
  "$root/K9k/Services/ClusterStore+K9sConfig.swift" \
  "$root/K9k/Services/ClusterStore+Manifests.swift" \
  "$root/K9k/Services/ClusterStore+NavigationHistory.swift" \
  "$root/K9k/Services/ClusterStore+Observability.swift" \
  "$root/K9k/Services/ClusterStore+PortForward.swift" \
  "$root/K9k/Services/ClusterStore+RBAC.swift" \
  "$root/K9k/Services/ClusterStore+ResourceBrowser.swift" \
  "$root/K9k/Services/ClusterStore+TerminalAndLogs.swift" \
  "$root/K9k/Services/ClusterStore+WorkloadActions.swift" \
  "$root/IntegrationTests/OnboardingRecoveryTests.swift" \
  -o "$scratch/onboarding-recovery-tests"

"$scratch/onboarding-recovery-tests"
