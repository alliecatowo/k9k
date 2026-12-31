#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-core-client-policy.XXXXXX")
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
export KUBECONFIG="$scratch/nonexistent-kubeconfig.yaml"

arch=$(uname -m)
target_macos="${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"
xcrun swiftc \
  -swift-version 6 \
  -D K9K_ALLOW_HELPER_OVERRIDE \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos${target_macos}" \
  "$root/K9k/App/AppRuntimeConfiguration.swift" \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/IPC/CoreClient.swift" \
  "$root/IntegrationTests/CoreClientPolicyTests.swift" \
  -o "$scratch/core-client-policy-tests"
"$scratch/core-client-policy-tests"
