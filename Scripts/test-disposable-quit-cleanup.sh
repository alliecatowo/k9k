#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-disposable-quit-cleanup.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

mkdir -p "$scratch/home/.config"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG=""
export K9K_DISPOSABLE_ONLY=1
export K9K_CORE_PATH="$scratch/nonexistent-k9k-core"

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
  "$root/K9k/Services/PortForwardAttemptCoordinator.swift" \
  "$root/K9k/Services/ClusterStore.swift" \
  "$root/IntegrationTests/DisposableQuitCleanupTests.swift" \
  -o "$scratch/disposable-quit-cleanup-tests"

"$scratch/disposable-quit-cleanup-tests"
