#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/k9k-workspace-geometry.XXXXXX")
cleanup() {
  rm -rf "$temporary_directory"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$temporary_directory/home/.config"
export HOME="$temporary_directory/home"
export XDG_CONFIG_HOME="$temporary_directory/home/.config"
export KUBECONFIG="$temporary_directory/nonexistent-kubeconfig.yaml"

arch=$(uname -m)
target_macos="${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"
xcrun swiftc \
  -swift-version 6 \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target "${arch}-apple-macos${target_macos}" \
  "$root/K9k/App/WorkspaceGeometry.swift" \
  "$root/Scripts/check-workspace-geometry.swift" \
  -o "$temporary_directory/check-workspace-geometry"
"$temporary_directory/check-workspace-geometry"

if grep -q '\.frame(minWidth: Self\..*WorkspaceSize' "$root/K9k/App/K9kApp.swift"; then
  echo "K9kApp must not impose a fixed content width that can exceed the visible display" >&2
  exit 1
fi

if grep -q '\.windowResizability(.contentMinSize)' "$root/K9k/App/K9kApp.swift"; then
  echo "K9kApp must use the screen-aware AppKit minimum instead of a fixed SwiftUI content minimum" >&2
  exit 1
fi

if grep -q '\.inspector(isPresented:' "$root/K9k/Features/K9kRootView.swift"; then
  echo "K9kRootView must keep the trailing inspector in-flow; Tahoe can place native inspector chrome beyond the window" >&2
  exit 1
fi
