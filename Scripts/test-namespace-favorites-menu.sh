#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-namespace-favorites-menu.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

xcrun swiftc \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target arm64-apple-macos26.0 \
  -swift-version 6 \
  "$root/K9k/Models/ClusterModels.swift" \
  "$root/K9k/Features/NamespaceFavoritesMenu.swift" \
  "$root/IntegrationTests/NamespaceFavoritesMenuTests.swift" \
  -o "$scratch/namespace-favorites-menu-tests"
"$scratch/namespace-favorites-menu-tests"
