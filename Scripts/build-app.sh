#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
helper="$root/Backend/bin/k9k-core"
if [ ! -x "$helper" ]; then
  echo "Missing built helper at $helper. Run Scripts/build-core.sh first." >&2
  exit 1
fi

derived="$root/DerivedData"
xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration Debug -sdk macosx \
  -jobs "${K9K_XCODE_JOBS:-2}" \
  -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build
app="$derived/Build/Products/Debug/K9k.app"
mkdir -p "$app/Contents/Resources"
cp "$helper" "$app/Contents/Resources/k9k-core"
chmod 755 "$app/Contents/Resources/k9k-core"
cp "$root/LICENSE" "$root/NOTICE.md" "$root/THIRD_PARTY_NOTICES.md" "$root/APPLE_SAMPLE_LICENSE.txt" "$app/Contents/Resources/"

# The helper must be present before the final bundle seal. Xcode's
# CODE_SIGNING_ALLOWED=NO build still produces a linker-signed arm64 app; adding
# a resource afterwards invalidates that seal and macOS can SIGKILL the nested
# executable. Re-seal this local Debug artifact ad hoc after bundling. Release
# signing/notarization uses the same ordering with a real identity.
codesign --force --sign - --identifier com.k9k.app.k9k-core "$app/Contents/Resources/k9k-core"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

# Smoke-test the bundled helper in an isolated HOME with a missing KUBECONFIG
# so local builds never read the developer's real kubeconfig.
smoke_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-helper-smoke.XXXXXX")
cleanup() {
  rm -rf "$smoke_dir"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$smoke_dir/.config"
printf '%s\n%s\n' \
  '{"version":1,"id":"smoke-health","operation":"health.ping"}' \
  '{"version":1,"id":"smoke-status","operation":"kubeconfig.status"}' \
  | env HOME="$smoke_dir" XDG_CONFIG_HOME="$smoke_dir/.config" KUBECONFIG="$smoke_dir/missing.yaml" \
      "$app/Contents/Resources/k9k-core" serve > "$smoke_dir/out.jsonl"
grep -q '"status":"ok"' "$smoke_dir/out.jsonl"
grep -q '"state":"missing"' "$smoke_dir/out.jsonl"

echo "Bundled helper: $app/Contents/Resources/k9k-core"
