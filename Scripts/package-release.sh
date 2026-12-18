#!/bin/sh
# Builds the Release K9k.app (bundled k9k-core helper, ad-hoc signed) and zips
# it for distribution. Usage: Scripts/package-release.sh <version> [outdir]
# Output: <outdir>/K9k-<version>-macos-arm64.zip (default outdir: dist).
# The bundle is NOT notarized. Scripts/notarize.sh is the hook for that.
set -eu

version=${1:?usage: package-release.sh <version> [outdir]}
version=${version#v}
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *)
    echo "Version '$version' must follow X.Y.Z format." >&2
    exit 1
    ;;
esac

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=${2:-"$root/dist"}
derived="$root/DerivedData-release"
mkdir -p "$out"

GOOS=darwin GOARCH=arm64 "$root/Scripts/build-core.sh"
if ! file "$root/Backend/bin/k9k-core" | grep -q 'arm64'; then
  echo "Bundled k9k-core binary is not arm64." >&2
  exit 1
fi

xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration Release -sdk macosx \
  -jobs "${K9K_XCODE_JOBS:-2}" \
  -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" build
app="$derived/Build/Products/Release/K9k.app"

mkdir -p "$app/Contents/Resources"
cp "$root/Backend/bin/k9k-core" "$app/Contents/Resources/k9k-core"
chmod 755 "$app/Contents/Resources/k9k-core"

# The helper must be in place before the bundle is sealed. Seal ad hoc here;
# notarize.sh re-signs everything with a Developer ID when credentials exist.
codesign --force --sign - "$app/Contents/Resources/k9k-core"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

# Verify the packaged helper responds cleanly under an isolated HOME and missing
# KUBECONFIG without touching any real kubeconfig on the build host.
smoke_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-release-smoke.XXXXXX")
trap 'rm -rf "$smoke_dir"' EXIT HUP INT TERM
printf '%s\n%s\n' \
  '{"version":1,"id":"rel-health","operation":"health.ping"}' \
  '{"version":1,"id":"rel-status","operation":"kubeconfig.status"}' \
  | env HOME="$smoke_dir" XDG_CONFIG_HOME="$smoke_dir/.config" KUBECONFIG="$smoke_dir/missing.yaml" \
      "$app/Contents/Resources/k9k-core" serve > "$smoke_dir/out.jsonl"
grep -q '"status":"ok"' "$smoke_dir/out.jsonl"
grep -q '"state":"missing"' "$smoke_dir/out.jsonl"

if [ "${NOTARIZE:-}" = "true" ]; then
  "$root/Scripts/notarize.sh" "$app"
fi

zip="$out/K9k-$version-macos-arm64.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
echo "Packaged $zip"
