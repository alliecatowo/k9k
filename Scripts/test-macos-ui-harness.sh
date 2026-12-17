#!/bin/sh
# Offline macOS SwiftUI + AppKit integration & layout harness using explicit
# disposable-only configuration, isolated HOME/XDG/KUBECONFIG, real k9k-core,
# and a local loopback TLS fake Kubernetes API server. Opens ZERO windows.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-macos-ui-harness.XXXXXX")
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
cat > "$iso_home/.kube/config" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-personal-cluster
clusters:
  - name: decoy-cluster
    cluster:
      server: https://127.0.0.1:1
users:
  - name: decoy-user
    user:
      token: decoy-personal-secret
contexts:
  - name: decoy-personal-cluster
    context:
      cluster: decoy-cluster
      user: decoy-user
EOF
chmod 600 "$iso_home/.kube/config"

export HOME="$iso_home"
export XDG_CONFIG_HOME="$iso_home/.config"
export KUBECONFIG="$scratch/missing-kubeconfig.yaml"

# Build real k9k-core helper and local loopback TLS fake API server.
(cd "$root/Backend" && go build -p "${K9K_GO_JOBS:-1}" -trimpath -o "$scratch/k9k-core" ./cmd/k9k-core)
go build -p "${K9K_GO_JOBS:-1}" -o "$scratch/fake-k8s-server" "$root/IntegrationTests/fake_k8s_server.go"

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
  "$root/K9k/App/WorkspaceCommandRouter.swift" \
  "$root/K9k/App/WorkspaceGeometry.swift" \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/Models/RecoveryModels.swift" \
  "$root/K9k/Models/EffectiveRBACModels.swift" \
  "$root/K9k/Models/SavedResourceQuery.swift" \
  "$root/K9k/Models/K9sViewColumns.swift" \
  "$root/K9k/IPC/CoreClient.swift" \
  "$root/K9k/Services/ClusterStore.swift" \
  "$root/K9k/Services/WindowScreenshotExporter.swift" \
  "$root/K9k/Features/SyntaxHighlightedTextView.swift" \
  "$root/K9k/Features/OnboardingRecoveryView.swift" \
  "$root/K9k/Features/SidebarView.swift" \
  "$root/K9k/Features/ResourceBrowserView.swift" \
  "$root/K9k/Features/ResourceInspectorView.swift" \
  "$root/K9k/Features/RolloutHistorySection.swift" \
  "$root/K9k/Features/HelmReleaseHistorySection.swift" \
  "$root/K9k/Features/HelmReleaseInspectionView.swift" \
  "$root/K9k/Features/HelmUpgradeView.swift" \
  "$root/K9k/Features/HelmRepositorySourcesView.swift" \
  "$root/K9k/Features/LogStreamView.swift" \
  "$root/K9k/Features/AccessCheckView.swift" \
  "$root/K9k/Features/CommandPaletteView.swift" \
  "$root/K9k/Features/KubeconfigContextManagerView.swift" \
  "$root/K9k/Features/NavigationHelpView.swift" \
  "$root/K9k/Features/ResourceSelectorsView.swift" \
  "$root/IntegrationTests/MacOSUIHarnessTests.swift" \
  -o "$scratch/macos-ui-harness-tests"

"$scratch/macos-ui-harness-tests"
