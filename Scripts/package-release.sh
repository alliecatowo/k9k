#!/bin/sh
# Builds the Release K9k.app (bundled k9k-core helper, ad-hoc signed unless
# NOTARIZE=true invokes Scripts/notarize.sh) and zips it for distribution.
# Usage: Scripts/package-release.sh <version> [outdir]
# Output: <outdir>/K9k-<version>-macos-arm64.zip and .sha256 (default outdir: dist).
set -eu

version=${1:?usage: package-release.sh <version> [outdir]}
version=${version#v}
version_lines=$(printf '%s\n' "$version" | wc -l | tr -d '[:space:]')
if [ "$version_lines" -ne 1 ] || \
   ! printf '%s\n' "$version" | LC_ALL=C grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  echo "Version '$version' must match strict semver (X.Y.Z or X.Y.Z-prerelease)." >&2
  exit 1
fi

case "${NOTARIZE:-false}" in
  true|false) ;;
  *)
    echo "NOTARIZE must be 'true', 'false', or unset (got '${NOTARIZE:-}')." >&2
    exit 1
    ;;
esac

stage_dir=""
smoke_dir=""
cleanup() {
  if [ -n "$stage_dir" ]; then
    rm -rf "$stage_dir"
  fi
  if [ -n "$smoke_dir" ]; then
    rm -rf "$smoke_dir"
  fi
}
trap cleanup EXIT HUP INT TERM

verify_arm64_macho() {
  target_bin="$1"
  if [ -L "$target_bin" ] || [ ! -f "$target_bin" ] || [ ! -x "$target_bin" ]; then
    echo "Missing or invalid Mach-O executable: $target_bin" >&2
    exit 1
  fi
  file_desc=$(file -b "$target_bin")
  if ! printf '%s\n' "$file_desc" | grep -Eq 'Mach-O.*arm64'; then
    echo "Binary is not arm64 Mach-O ($target_bin): $file_desc" >&2
    exit 1
  fi
  lipo_archs=$(lipo -archs "$target_bin")
  case " $lipo_archs " in
    *" arm64 "*) ;;
    *)
      echo "Binary lipo -archs mismatch ($target_bin): expected arm64, got '$lipo_archs'" >&2
      exit 1
      ;;
  esac
}

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${2:-"$root/dist"}
derived="$root/DerivedData-release"
mkdir -p "$out"

GOOS=darwin GOARCH=arm64 "$root/Scripts/build-core.sh"
verify_arm64_macho "$root/Backend/bin/k9k-core"

xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration Release -sdk macosx \
  -jobs "${K9K_XCODE_JOBS:-2}" \
  -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" build

built_app="$derived/Build/Products/Release/K9k.app"
if [ ! -d "$built_app" ]; then
  echo "Built app bundle missing at $built_app." >&2
  exit 1
fi

# Stage into a fresh clean directory so DerivedData products and dSYMs are
# never mutated in place.
stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-release-stage.XXXXXX")
app="$stage_dir/K9k.app"
ditto "$built_app" "$app"

mkdir -p "$app/Contents/Resources"
cp "$root/Backend/bin/k9k-core" "$app/Contents/Resources/k9k-core"
chmod 755 "$app/Contents/Resources/k9k-core"

verify_arm64_macho "$app/Contents/MacOS/K9k"
verify_arm64_macho "$app/Contents/Resources/k9k-core"

# Strip N_SO/N_OSO debug-map host paths from the staged Release binary while
# keeping dSYMs untouched in DerivedData.
strip -S "$app/Contents/MacOS/K9k"
if strings - "$app/Contents/MacOS/K9k" | grep -Fq -- "$root"; then
  echo "Host workspace path leaked into staged Release binary: $app/Contents/MacOS/K9k" >&2
  exit 1
fi

# The helper must be in place and binaries stripped before sealing the bundle.
# Sign with Developer ID and notarize when NOTARIZE=true; otherwise seal ad hoc.
if [ "${NOTARIZE:-false}" = "true" ]; then
  "$root/Scripts/notarize.sh" "$app"
else
  codesign --force --sign - --identifier com.k9k.app.k9k-core "$app/Contents/Resources/k9k-core"
  codesign --force --sign - "$app"
  codesign --verify --strict "$app/Contents/Resources/k9k-core"
  codesign --verify --deep --strict "$app"
fi

# Verify the finally signed packaged helper responds cleanly under an isolated
# HOME and missing KUBECONFIG without touching any real kubeconfig on the host.
smoke_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-release-smoke.XXXXXX")
mkdir -p "$smoke_dir/.config"
printf '%s\n%s\n' \
  '{"version":1,"id":"rel-health","operation":"health.ping"}' \
  '{"version":1,"id":"rel-status","operation":"kubeconfig.status"}' \
  | env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
      -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT \
      -u K9S_CONFIG_DIR -u K9K_DISPOSABLE_ONLY \
      HOME="$smoke_dir" XDG_CONFIG_HOME="$smoke_dir/.config" KUBECONFIG="$smoke_dir/missing.yaml" \
      "$app/Contents/Resources/k9k-core" serve > "$smoke_dir/out.jsonl"
grep -q '"status":"ok"' "$smoke_dir/out.jsonl"
grep -q '"state":"missing"' "$smoke_dir/out.jsonl"

zip_name="K9k-$version-macos-arm64.zip"
zip="$out/$zip_name"
rm -f "$zip" "$zip.sha256"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$zip"
zip_sha=$(shasum -a 256 "$zip" | awk '{print $1}')
printf '%s  %s\n' "$zip_sha" "$zip_name" > "$zip.sha256"
(cd "$out" && shasum -a 256 -c "${zip_name}.sha256" >/dev/null)
echo "Packaged $zip"
echo "Checksum $zip.sha256 ($zip_sha)"
