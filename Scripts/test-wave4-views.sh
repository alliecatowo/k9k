#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-wave4-views.XXXXXX")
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
  "$root/K9k/App/WorkspaceCommandRouter.swift" \
  "$root/K9k/Models/InspectorSection.swift" \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/Models/KubeconfigStatusModels.swift" \
  "$root/K9k/Models/SensitiveMetadataRedactor.swift" \
  "$root/K9k/Models/OperationalDiagnostic.swift" \
  "$root/K9k/Models/OnboardingRecoveryPresentation.swift" \
  "$root/K9k/Models/EffectiveRBACModels.swift" \
  "$root/K9k/Models/SavedResourceQuery.swift" \
  "$root/K9k/Models/K9sViewColumns.swift" \
  "$root/K9k/Models/KubernetesQuantityParser.swift" \
  "$root/K9k/IPC/CoreClient.swift" \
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
  "$root/K9k/Features/LogStreamReload.swift" \
  "$root/K9k/Features/LogStreamTail.swift" \
  "$root/K9k/Features/NamespaceFavoritesMenu.swift" \
  "$root/K9k/Features/ResourceStatusStyle.swift" \
  "$root/K9k/Features/CommandPaletteView.swift" \
  "$root/IntegrationTests/Wave4ViewsTests.swift" \
  -o "$scratch/wave4-views-tests"

"$scratch/wave4-views-tests"
