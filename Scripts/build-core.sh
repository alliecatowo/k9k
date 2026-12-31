#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$root/Backend/bin"
cd "$root/Backend"

export MACOSX_DEPLOYMENT_TARGET="${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"
target_os="${GOOS:-$(uname -s | tr '[:upper:]' '[:lower:]')}"
ldflags=""
if [ "${K9K_BUILD_CONFIGURATION:-Debug}" = "Release" ] || [ "${K9K_STRIP_HELPER:-false}" = "true" ]; then
  ldflags="-s -w"
fi
if [ "$target_os" = "darwin" ]; then
  CGO_CFLAGS="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}${CGO_CFLAGS:+ $CGO_CFLAGS}" \
  CGO_LDFLAGS="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}${CGO_LDFLAGS:+ $CGO_LDFLAGS}" \
  go build -p "${K9K_GO_JOBS:-2}" -trimpath -buildvcs=true ${ldflags:+-ldflags "$ldflags"} -o "$root/Backend/bin/k9k-core" ./cmd/k9k-core
else
  go build -p "${K9K_GO_JOBS:-2}" -trimpath -buildvcs=true ${ldflags:+-ldflags "$ldflags"} -o "$root/Backend/bin/k9k-core" ./cmd/k9k-core
fi
