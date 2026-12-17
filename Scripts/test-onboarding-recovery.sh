#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-onboarding-recovery.XXXXXX")
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" >/dev/null 2>&1 || true
  fi
  rm -rf "$scratch"
}
trap cleanup EXIT HUP INT TERM

# Preserve Go compiler/module caches while strictly isolating HOME, XDG, and KUBECONFIG.
GOMODCACHE=$(go env GOMODCACHE)
GOCACHE=$(go env GOCACHE)
export GOMODCACHE GOCACHE

iso_home="$scratch/home"
mkdir -p "$iso_home/.kube" "$iso_home/.config"
# Plant a synthetic decoy in isolated HOME/.kube/config to prove explicit
# KUBECONFIG never falls back to default user config.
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

export HOME="$iso_home"
export XDG_CONFIG_HOME="$iso_home/.config"
export KUBECONFIG="$scratch/missing-kubeconfig.yaml"

# Build real k9k-core helper and local loopback TLS fake API server.
(cd "$root/Backend" && go build -p "${K9K_GO_JOBS:-2}" -trimpath -o "$scratch/k9k-core" ./cmd/k9k-core)
go build -p "${K9K_GO_JOBS:-2}" -o "$scratch/fake-k8s-server" "$root/IntegrationTests/fake_k8s_server.go"

"$scratch/fake-k8s-server" > "$scratch/server-url.txt" &
server_pid=$!

attempts=0
while [ ! -s "$scratch/server-url.txt" ]; do
  attempts=$((attempts + 1))
  if [ "$attempts" -gt 100 ]; then
    echo "Timed out waiting for local fake Kubernetes API server" >&2
    exit 1
  fi
  sleep 0.05
done
server_url=$(head -n 1 "$scratch/server-url.txt")

export K9K_CORE_PATH="$scratch/k9k-core"
export K9K_TEST_SERVER_URL="$server_url"
export K9K_TEST_SCRATCH="$scratch"

arch=$(uname -m)
xcrun swiftc \
  -swift-version 6 \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos26.0" \
  "$root/K9k/App/AppRuntimeConfiguration.swift" \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/Models/RecoveryModels.swift" \
  "$root/K9k/Models/EffectiveRBACModels.swift" \
  "$root/K9k/Models/SavedResourceQuery.swift" \
  "$root/K9k/Models/K9sViewColumns.swift" \
  "$root/K9k/Models/ImageScanConfiguration.swift" \
  "$root/K9k/IPC/CoreClient.swift" \
  "$root/K9k/Services/ClusterStore.swift" \
  "$root/IntegrationTests/OnboardingRecoveryTests.swift" \
  -o "$scratch/onboarding-recovery-tests"

"$scratch/onboarding-recovery-tests"
