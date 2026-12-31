#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-wave5-part1.XXXXXX")
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$scratch/home/.config"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG=""
export K9K_DISPOSABLE_ONLY=1

arch=$(uname -m)
target_macos="${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"
xcrun swiftc \
  -swift-version 6 \
  -D K9K_ALLOW_HELPER_OVERRIDE \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos${target_macos}" \
  "$root/K9k/App/AppRuntimeConfiguration.swift" \
  "$root/K9k/Models/FeatureLimits.swift" \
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
  "$root/K9k/Features/ResourceStatusStyle.swift" \
  "$root/K9k/Features/SensitivePasteboard.swift" \
  "$root/K9k/Features/SyntaxHighlightedTextView.swift" \
  "$root/K9k/Features/ManifestDiffView.swift" \
  "$root/K9k/Features/ManifestWorkspaceView.swift" \
  "$root/K9k/Features/K9sPluginRunnerView.swift" \
  "$root/K9k/Features/PodFileTransferView.swift" \
  "$root/K9k/Features/BenchmarkHistory.swift" \
  "$root/K9k/Features/HTTPBenchmarkView.swift" \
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
  "$root/IntegrationTests/Wave5Part1Tests.swift" \
  -o "$scratch/wave5-part1-tests"

"$scratch/wave5-part1-tests"
