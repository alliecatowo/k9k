#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "K9k requires Xcode 26 or later. Install it from Apple and select it with xcode-select." >&2
  exit 1
fi

if ! command -v go >/dev/null 2>&1; then
  echo "K9k requires Go (see Backend/go.mod or run 'mise install')." >&2
  exit 1
fi

xcodebuild -version
go version
(cd "$root/Backend" && go mod download)
