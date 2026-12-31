#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-log-stream-reload.XXXXXX")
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
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos${target_macos}" \
  "$root/K9k/Features/LogStreamReload.swift" \
  "$root/IntegrationTests/LogStreamReloadTests.swift" \
  -o "$scratch/log-stream-reload-tests"

"$scratch/log-stream-reload-tests"
