#!/bin/sh
# Developer ID signing and notarization hook, run by package-release.sh when
# NOTARIZE=true (the release workflow sets it once the secrets below exist).
# Usage: Scripts/notarize.sh <path/to/K9k.app>
#
# Required environment:
#   DEVELOPER_ID_APPLICATION  signing identity, e.g. "Developer ID Application: Name (TEAMID)"
#   APPLE_ID, APPLE_TEAM_ID, APPLE_APP_PASSWORD   notarytool credentials
# The signing certificate must already be in the default keychain (the workflow
# imports it from the DEVELOPER_ID_CERT_P12 / DEVELOPER_ID_CERT_PASSWORD secrets).
set -eu

app=${1:?usage: notarize.sh <K9k.app>}
: "${DEVELOPER_ID_APPLICATION:?}" "${APPLE_ID:?}" "${APPLE_TEAM_ID:?}" "${APPLE_APP_PASSWORD:?}"

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
if [ ! -d "$app" ]; then
  echo "App bundle not found: $app" >&2
  exit 1
fi
if [ ! -x "$app/Contents/Resources/k9k-core" ]; then
  echo "Bundled k9k-core helper is missing or not executable inside $app" >&2
  exit 1
fi

# Inside-out: helper first, then the bundle, both with hardened runtime.
codesign --force --timestamp --options runtime --identifier com.k9k.app.k9k-core \
  --sign "$DEVELOPER_ID_APPLICATION" "$app/Contents/Resources/k9k-core"
codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" \
  --entitlements "$root/K9k/K9k.entitlements" "$app"
codesign --verify --strict "$app/Contents/Resources/k9k-core"
codesign --verify --deep --strict "$app"

old_umask=$(umask)
umask 077
tmp=$(mktemp -d "${TMPDIR:-/tmp}/k9k-notarize.XXXXXX")
umask "$old_umask"
cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Store notarization credentials in an ephemeral keychain via PTY prompt so
# APPLE_APP_PASSWORD is never passed on any process command line.
notary_keychain="$tmp/notary.keychain-db"
notary_profile="k9k-notary-$$"
kc_pass=$(uuidgen)
security create-keychain -p "$kc_pass" "$notary_keychain"
security set-keychain-settings -lut 3600 "$notary_keychain"
security unlock-keychain -p "$kc_pass" "$notary_keychain"

ruby -rpty -e '
  profile, apple_id, team_id, keychain = ARGV
  password = ENV.fetch("APPLE_APP_PASSWORD")
  cmd = [
    "xcrun", "notarytool", "store-credentials", profile,
    "--apple-id", apple_id,
    "--team-id", team_id,
    "--keychain", keychain,
    "--no-validate",
  ]
  PTY.spawn(*cmd) do |r, w, pid|
    w.sync = true
    sent = false
    buf = String.new
    begin
      loop do
        chunk = r.readpartial(4096)
        buf << chunk
        if !sent && buf.downcase.include?("password")
          w.write("#{password}\n")
          sent = true
        end
      end
    rescue EOFError, Errno::EIO
      nil
    ensure
      r.close unless r.closed?
      w.close unless w.closed?
    end
    _, status = Process.wait2(pid)
    unless status.success?
      warn "notarytool store-credentials failed (exit #{status.exitstatus}): #{buf.gsub(password, "[REDACTED]")}"
      exit 1
    end
  end
' "$notary_profile" "$APPLE_ID" "$APPLE_TEAM_ID" "$notary_keychain"

ditto -c -k --keepParent --norsrc --noextattr "$app" "$tmp/notarize.zip"
xcrun notarytool submit "$tmp/notarize.zip" \
  --keychain-profile "$notary_profile" \
  --keychain "$notary_keychain" \
  --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
