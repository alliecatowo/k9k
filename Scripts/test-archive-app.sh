#!/bin/sh
# Exercises Scripts/archive-app.sh with a throwaway ad-hoc signed bundle,
# including failed and interrupted ditto runs. Publishes nothing.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-archive-test.XXXXXX")
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "test-archive-app: $1" >&2
  exit 1
}

app="$scratch/K9k.app"
out="$scratch/dist"
zip="K9k-0.0.0-test.zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp /usr/bin/true "$app/Contents/MacOS/K9k"
cp /usr/bin/true "$app/Contents/Resources/k9k-core"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>K9k</string>
<key>CFBundleIdentifier</key><string>com.k9k.archive-test</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$app" 2>/dev/null

check_published() {
  (cd "$out" && shasum -a 256 -c "$zip.sha256" >/dev/null) || fail "checksum mismatch"
  entries=$(find "$out" -mindepth 1 -maxdepth 1)
  entry_count=$(printf '%s\n' "$entries" | awk 'NF { count++ } END { print count + 0 }')
  [ "$entry_count" = 2 ] || fail "unexpected files left in $out: $entries"
}

"$root/Scripts/archive-app.sh" "$app" "$out" "$zip"
check_published
previous=$(cat "$out/$zip.sha256")

# A ditto that writes a truncated archive, then fails or is interrupted.
mkdir "$scratch/bin"
cat > "$scratch/bin/ditto" <<'STUB'
#!/bin/sh
for last; do :; done
printf 'truncated' > "$last"
if [ "$STUB_MODE" = signal ]; then
  kill -TERM "$PPID"
  exit 0
fi
exit 1
STUB
chmod 755 "$scratch/bin/ditto"

for mode in fail signal; do
  if STUB_MODE=$mode PATH="$scratch/bin:$PATH" "$root/Scripts/archive-app.sh" "$app" "$out" "$zip" 2>/dev/null; then
    fail "$mode run reported success"
  fi
  check_published
  [ "$(cat "$out/$zip.sha256")" = "$previous" ] || fail "$mode run replaced the previous archive"
done

"$root/Scripts/archive-app.sh" "$app" "$out" "$zip"
check_published
echo "Release archive tests passed"
