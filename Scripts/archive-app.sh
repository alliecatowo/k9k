#!/bin/sh
# Zips a signed .app into <outdir>/<zip-name> plus <zip-name>.sha256.
# The archive is built and verified under a temporary name, so a failed or
# interrupted run leaves any previous archive untouched and no partial output.
# Usage: Scripts/archive-app.sh <app> <outdir> <zip-name>
set -eu

app=${1:?usage: archive-app.sh <app> <outdir> <zip-name>}
out=${2:?usage: archive-app.sh <app> <outdir> <zip-name>}
zip_name=${3:?usage: archive-app.sh <app> <outdir> <zip-name>}

mkdir -p "$out"
work=""
cleanup() {
  if [ -n "$work" ]; then
    rm -rf "$work"
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Inside <outdir> so the final renames stay on one filesystem.
work=$(mktemp -d "$out/.archive.XXXXXX")
ditto -c -k --keepParent --norsrc --noextattr "$app" "$work/$zip_name"

# Ship only what survives a round trip: same files, intact signature.
mkdir "$work/extracted"
ditto -x -k "$work/$zip_name" "$work/extracted"
extracted="$work/extracted/$(basename "$app")"
diff -rq --no-dereference "$app" "$extracted" >/dev/null || {
  echo "Archive does not match the staged app: $zip_name" >&2
  exit 1
}
codesign --verify --deep --strict "$extracted"

(cd "$work" && shasum -a 256 "$zip_name" > "$zip_name.sha256" && shasum -a 256 -c "$zip_name.sha256" >/dev/null)

# Drop the old checksum first: a checksum must never describe another zip.
rm -f "$out/$zip_name.sha256"
mv -f "$work/$zip_name" "$out/$zip_name"
mv -f "$work/$zip_name.sha256" "$out/$zip_name.sha256"
