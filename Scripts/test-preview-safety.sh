#!/bin/sh
# Independent, strictly offline QA & safety audit test suite for K9k's local
# preview packaging (`Scripts/package-preview.sh`) and preview documentation
# (`Docs/LOCAL_PREVIEW_DEMO.md`).
#
# Uses ONLY isolated temp directories, strictly invented files, and failing
# sentinel stubs for xcodebuild/xcrun/go/kind/kubectl/docker/open.
# Never connects to clusters, never reads real kubeconfigs or preferences,
# never launches GUI apps, and never builds Xcode or Go targets.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-safety.XXXXXX")
# shellcheck disable=SC2329
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Isolate HOME/XDG/KUBECONFIG and scrub proxy overrides.
mkdir -p "$scratch/home/.kube" "$scratch/home/.config" "$scratch/stub-bin"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG="$scratch/nonexistent-kubeconfig.yaml"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy \
  KUBERNETES_MASTER KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT \
  DOCKER_HOST

sentinel_log="$scratch/sentinel-invoked.log"

# Failing sentinel stubs guarantee rejected or dry-run calls never invoke
# external build, cluster, or GUI launch tools.
# Note: macOS system /usr/bin/ruby queries `xcrun --sdk macosx --show-sdk-path`
# at startup via rbconfig; allow that harmless read-only SDK query while still
# tripping on any real xcrun tool invocation (e.g. `xcrun metal`, `xcrun swiftc`).
for tool in xcodebuild go kind kubectl docker open; do
  cat > "$scratch/stub-bin/$tool" <<EOF
#!/bin/sh
printf '%s %s\n' "$tool" "\$*" >> "$sentinel_log"
exit 99
EOF
  chmod +x "$scratch/stub-bin/$tool"
done
cat > "$scratch/stub-bin/xcrun" <<EOF
#!/bin/sh
if [ "\$*" = "--sdk macosx --show-sdk-path" ]; then
  exec /usr/bin/xcrun "\$@"
fi
printf 'xcrun %s\n' "\$*" >> "$sentinel_log"
exit 99
EOF
chmod +x "$scratch/stub-bin/xcrun"
export PATH="$scratch/stub-bin:$PATH"

passed=0
failed=0

pass_test() {
  printf 'PASS: %s\n' "$1"
  passed=$((passed + 1))
}

fail_test() {
  printf 'FAIL: %s\n' "$1" >&2
  failed=$((failed + 1))
}

reset_sentinel() {
  rm -f "$sentinel_log"
}

check_sentinel_untouched() {
  label="$1"
  if [ -e "$sentinel_log" ]; then
    printf '  -> sentinel invoked during "%s":\n' "$label" >&2
    sed 's/^/     /' "$sentinel_log" >&2
    return 1
  fi
  return 0
}

assert_ok() {
  label="$1"
  shift
  reset_sentinel
  if "$@" >"$scratch/last.out" 2>"$scratch/last.err"; then
    if check_sentinel_untouched "$label"; then
      pass_test "$label"
    else
      fail_test "$label (invoked forbidden build/cluster/GUI tool)"
    fi
  else
    printf '  -> stderr: %s\n' "$(tr '\n' ' ' < "$scratch/last.err")" >&2
    check_sentinel_untouched "$label" || true
    fail_test "$label (expected exit 0)"
  fi
}

assert_rejected() {
  label="$1"
  shift
  reset_sentinel
  if "$@" >"$scratch/last.out" 2>"$scratch/last.err"; then
    printf '  -> stdout: %s\n' "$(tr '\n' ' ' < "$scratch/last.out")" >&2
    check_sentinel_untouched "$label" || true
    fail_test "$label (unexpectedly succeeded)"
  else
    if check_sentinel_untouched "$label"; then
      pass_test "$label"
    else
      fail_test "$label (failed via build/tool sentinel instead of input/outdir guard)"
    fi
  fi
}

doc="$root/Docs/LOCAL_PREVIEW_DEMO.md"
pkg="$root/Scripts/package-preview.sh"

# =============================================================================
# 1. Docs/LOCAL_PREVIEW_DEMO.md protection & isolation contract
# =============================================================================
if [ ! -f "$doc" ]; then
  fail_test "Docs/LOCAL_PREVIEW_DEMO.md exists"
else
  pass_test "Docs/LOCAL_PREVIEW_DEMO.md exists"

  for hygiene_doc in \
    "$root/Docs/LOCAL_PREVIEW_DEMO.md" \
    "$root/Docs/SIGNING_AND_NOTARIZATION.md" \
    "$root/Docs/RELEASE_AUDIT.md" \
    "$root/Docs/DISPOSABLE_KIND_TEST_PLAN.md" \
    "$root/Docs/site/content/getting-started.md" \
    "$root/README.md" \
    "$root/packaging/homebrew/k9k.rb.tmpl" \
    "$root/.github/workflows/release.yml"
  do
    rel_doc="${hygiene_doc#"$root"/}"
    if [ ! -f "$hygiene_doc" ]; then
      fail_test "$rel_doc exists for quarantine/Gatekeeper hygiene check"
    elif grep -Eqi 'xattr\b|com\.apple\.quarantine|spctl[[:space:]]+--master-disable|right-click[,[:space:]]+Open' "$hygiene_doc"; then
      fail_test "$rel_doc contains NO quarantine/Gatekeeper bypass advice"
    else
      pass_test "$rel_doc contains NO quarantine/Gatekeeper bypass advice"
    fi
  done

  # Check that Scripts/kind-down.sh does not appear as an unconditional setup step
  # before Scripts/kind-up.sh (teardown in the final cleanup section is allowed).
  if ruby -e '
    text = File.read(ARGV[0])
    up_idx = text.index("Scripts/kind-up.sh")
    down_idx = text.index("Scripts/kind-down.sh")
    if down_idx && (!up_idx || down_idx < up_idx)
      exit 1
    end
  ' "$doc"; then
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md has NO unconditional Scripts/kind-down.sh setup step"
  else
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md has NO unconditional Scripts/kind-down.sh setup step"
  fi

  if grep -qi 'ad-hoc' "$doc" \
    && grep -q 'codesign --sign -' "$doc" \
    && grep -Eqi '(not[*_]*[[:space:]]+Developer ID|Developer ID.*absent)' "$doc" \
    && grep -Eqi 'not[*_]*[[:space:]]+notarized' "$doc"; then
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md truthfully discloses ad-hoc local signing (no Developer ID / not notarized)"
  else
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md truthfully discloses ad-hoc local signing (no Developer ID / not notarized)"
  fi

  # Verify demo storyboard aligns with real 5-persona Kind fixture and avoids v1/services on k9k-rollout-readonly.
  if grep -Fq 'kind-<cluster>' "$doc" \
    && grep -Fq 'k9k-ns-scoped' "$doc" \
    && grep -Fq 'k9k-logs-denied' "$doc" \
    && grep -Fq 'k9k-rollout-readonly' "$doc" \
    && grep -Fq 'k9k-broken-ref' "$doc" \
    && grep -Fq 'StatefulSet' "$doc" \
    && ! grep -Eq 'Deployment[[:space:]]*→[[:space:]]*Service[[:space:]]*→[[:space:]]*Pod' "$doc"; then
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md matches real 5-persona Kind fixture (avoids v1/services on k9k-rollout-readonly)"
  else
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md matches real 5-persona Kind fixture (avoids v1/services on k9k-rollout-readonly)"
  fi

  if grep -Fq 'SIGNING_AND_NOTARIZATION.md' "$doc" \
    && grep -Fq 'SIGNING_AND_NOTARIZATION.md' "$root/Docs/RELEASE_AUDIT.md"; then
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md and Docs/RELEASE_AUDIT.md link to SIGNING_AND_NOTARIZATION.md"
  else
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md and Docs/RELEASE_AUDIT.md link to SIGNING_AND_NOTARIZATION.md"
  fi

  signing_doc="$root/Docs/SIGNING_AND_NOTARIZATION.md"
  if [ ! -f "$signing_doc" ]; then
    fail_test "Docs/SIGNING_AND_NOTARIZATION.md exists"
  else
    pass_test "Docs/SIGNING_AND_NOTARIZATION.md exists"
    if grep -Fq 'codesign --sign -' "$signing_doc" \
      && grep -Fq 'Signature=adhoc' "$signing_doc" \
      && grep -Fq 'TeamIdentifier=not set' "$signing_doc" \
      && grep -Fq 'spctl --assess --type execute -vv' "$signing_doc" \
      && grep -Fq 'xcrun stapler validate' "$signing_doc" \
      && grep -Fq 'codesign --verify --deep --strict --verbose=2' "$signing_doc"; then
      pass_test "Docs/SIGNING_AND_NOTARIZATION.md separates local ad-hoc preview from Developer ID notarized distribution"
    else
      fail_test "Docs/SIGNING_AND_NOTARIZATION.md separates local ad-hoc preview from Developer ID notarized distribution"
    fi

    if ruby -e '
      text = File.read(ARGV[0])
      required = %w[
        DEVELOPER_ID_CERT_P12
        DEVELOPER_ID_CERT_PASSWORD
        DEVELOPER_ID_APPLICATION
        APPLE_ID
        APPLE_TEAM_ID
        APPLE_APP_PASSWORD
        NOTARIZE
        HOMEBREW_TAP_DEPLOY_KEY
        Scripts/notarize.sh
        Scripts/package-release.sh
        .github/workflows/release.yml
        packaging/homebrew/k9k.rb.tmpl
      ]
      missing = required.reject { |tok| text.include?(tok) }
      unless missing.empty?
        warn "Docs/SIGNING_AND_NOTARIZATION.md missing required repo references: #{missing.join(", ")}"
        exit 1
      end
    ' "$signing_doc"; then
      pass_test "Docs/SIGNING_AND_NOTARIZATION.md grounds all signing/notarization secrets, env vars, and scripts"
    else
      fail_test "Docs/SIGNING_AND_NOTARIZATION.md grounds all signing/notarization secrets, env vars, and scripts"
    fi
  fi

  for launch_open_doc in \
    "$root/Docs/LOCAL_PREVIEW_DEMO.md" \
    "$root/Docs/DISPOSABLE_KIND_TEST_PLAN.md" \
    "$root/Docs/site/content/getting-started.md" \
    "$root/README.md" \
    "$root/Scripts/package-preview.sh"
  do
    rel_doc="${launch_open_doc#"$root"/}"
    if [ ! -f "$launch_open_doc" ]; then
      fail_test "$rel_doc exists for LaunchServices open --env check"
    elif ruby -e '
      File.foreach(ARGV[0]).with_index(1) do |line, lineno|
        if line.match?(/\bopen\s+(?:-W\s+-n|-n\s+-W)\b(?!.*--env\b)/)
          warn "#{ARGV[0]}:#{lineno}: bare LaunchServices open without --env: #{line.strip}"
          exit 1
        end
      end
    ' "$launch_open_doc"; then
      pass_test "$rel_doc does NOT use bare LaunchServices open -W -n without --env"
    else
      fail_test "$rel_doc does NOT use bare LaunchServices open -W -n without --env"
    fi
  done

  for launch_iso_doc in \
    "$root/Docs/LOCAL_PREVIEW_DEMO.md" \
    "$root/Docs/site/content/getting-started.md" \
    "$root/Scripts/package-preview.sh"
  do
    rel_doc="${launch_iso_doc#"$root"/}"
    if [ ! -f "$launch_iso_doc" ]; then
      fail_test "$rel_doc exists for direct-executable isolated launch check"
    elif ruby -e '
      path = ARGV[0]
      text = File.read(path)
      if path.end_with?("Scripts/package-preview.sh")
        m = text.match(/Safe Disposable Launch Example.*?\nEOF\b/m)
        abort("Missing Safe Disposable Launch Example heredoc block in #{path}") unless m
        text = m[0]
      end
      required = [
        "Contents/MacOS/K9k",
        "env -u",
        "HOME=",
        "XDG_CONFIG_HOME=",
        "KUBECONFIG=\"\"",
        "K9K_DISPOSABLE_ONLY=1",
        "--disposable-only --read-only"
      ]
      missing = required.reject { |tok| text.include?(tok) }
      unless missing.empty?
        warn "#{path} missing isolated launch tokens: #{missing.join(", ")}"
        exit 1
      end
    ' "$launch_iso_doc"; then
      pass_test "$rel_doc specifies direct-executable isolated launch (Contents/MacOS/K9k, env -u, HOME, XDG_CONFIG_HOME, KUBECONFIG=\"\", K9K_DISPOSABLE_ONLY=1, --disposable-only --read-only)"
    else
      fail_test "$rel_doc specifies direct-executable isolated launch (Contents/MacOS/K9k, env -u, HOME, XDG_CONFIG_HOME, KUBECONFIG=\"\", K9K_DISPOSABLE_ONLY=1, --disposable-only --read-only)"
    fi
  done
fi

if [ "${1:-}" = "--docs-only" ]; then
  printf '\nPreview docs QA summary: %d passed, %d failed\n' "$passed" "$failed"
  exit $((failed > 0))
fi

# =============================================================================
# 2. Scripts/package-preview.sh syntax, flags, and valid dry-run
# =============================================================================
if sh -n "$pkg"; then
  pass_test "Scripts/package-preview.sh passes POSIX sh -n syntax check"
else
  fail_test "Scripts/package-preview.sh passes POSIX sh -n syntax check"
fi

assert_rejected "package-preview.sh rejects unknown flag --bogus" \
  "$pkg" --dry-run --bogus "$scratch/out-bogus"

assert_rejected "package-preview.sh rejects --configuration with missing argument" \
  "$pkg" --dry-run --configuration

assert_rejected "package-preview.sh rejects --configuration Invalid" \
  "$pkg" --dry-run --configuration Invalid "$scratch/out-invalid"

assert_rejected "package-preview.sh rejects --configuration=Invalid" \
  "$pkg" --dry-run --configuration=Invalid "$scratch/out-invalid-eq"

assert_rejected "package-preview.sh rejects unexpected extra positional argument" \
  "$pkg" --dry-run "$scratch/out-a" "$scratch/out-b"

assert_rejected "package-preview.sh rejects explicit empty outdir argument" \
  "$pkg" --dry-run ""

fresh_debug="$scratch/fresh-preview-debug"
assert_ok "package-preview.sh --dry-run succeeds on fresh unique temp dir (Debug)" \
  "$pkg" --dry-run "$fresh_debug"
if grep -qi 'ad-hoc' "$scratch/last.out" && grep -qi 'not notarized' "$scratch/last.out"; then
  pass_test "package-preview.sh --dry-run discloses ad-hoc non-notarized signing"
else
  fail_test "package-preview.sh --dry-run discloses ad-hoc non-notarized signing"
fi
if [ -e "$fresh_debug" ]; then
  fail_test "package-preview.sh --dry-run does not create output directory"
else
  pass_test "package-preview.sh --dry-run does not create output directory"
fi

fresh_release="$scratch/fresh-preview-release"
assert_ok "package-preview.sh --dry-run --configuration Release succeeds on fresh unique temp dir" \
  "$pkg" --dry-run --configuration Release "$fresh_release"

assert_ok "package-preview.sh --dry-run --allow-dirty --configuration Release succeeds on fresh unique temp dir" \
  "$pkg" --dry-run --allow-dirty --configuration Release "$scratch/fresh-preview-release-dirty"

# =============================================================================
# 3. Negative outdir / overwrite safety guards (--dry-run and non-dry-run)
# =============================================================================
run_outdir_rejection_pair() {
  pair_label="$1"
  pair_target="$2"
  assert_rejected "package-preview.sh --dry-run refuses $pair_label" \
    "$pkg" --dry-run "$pair_target"
  assert_rejected "package-preview.sh non-dry-run refuses $pair_label" \
    "$pkg" "$pair_target"
}

run_outdir_rejection_pair "HOME ($HOME)" "$HOME"
run_outdir_rejection_pair "repo root ($root)" "$root"
run_outdir_rejection_pair "Scripts dir ($root/Scripts)" "$root/Scripts"
if [ -e "$root/.git" ]; then
  run_outdir_rejection_pair "repo .git dir ($root/.git)" "$root/.git"
fi
run_outdir_rejection_pair "/tmp" "/tmp"

# Symlinked outdir pointing to a directory with unrelated user files
sym_target="$scratch/sym-real-target"
mkdir -p "$sym_target"
printf 'precious-symlink-target-data\n' > "$sym_target/important.txt"
ln -s "$sym_target" "$scratch/sym-outdir"

run_outdir_rejection_pair "symlinked outdir" "$scratch/sym-outdir"
if [ -f "$sym_target/important.txt" ] && [ "$(cat "$sym_target/important.txt")" = "precious-symlink-target-data" ]; then
  pass_test "symlinked outdir target important.txt untouched"
else
  fail_test "symlinked outdir target important.txt untouched"
fi

# Symlink inside outdir (K9k.app symlink and PREVIEW_MANIFEST.txt symlink)
outdir_sym_app="$scratch/outdir-with-app-symlink"
app_sym_target="$scratch/app-sym-target"
mkdir -p "$outdir_sym_app" "$app_sym_target"
printf 'do-not-clobber-via-app-symlink\n' > "$app_sym_target/important.txt"
ln -s "$app_sym_target" "$outdir_sym_app/K9k.app"

run_outdir_rejection_pair "outdir containing symlinked K9k.app" "$outdir_sym_app"
if [ -f "$app_sym_target/important.txt" ] && [ "$(cat "$app_sym_target/important.txt")" = "do-not-clobber-via-app-symlink" ]; then
  pass_test "symlinked K9k.app target important.txt untouched"
else
  fail_test "symlinked K9k.app target important.txt untouched"
fi

outdir_sym_manifest="$scratch/outdir-with-manifest-symlink"
mkdir -p "$outdir_sym_manifest"
printf 'do-not-clobber-manifest-target\n' > "$scratch/manifest-target.txt"
ln -s "$scratch/manifest-target.txt" "$outdir_sym_manifest/PREVIEW_MANIFEST.txt"

run_outdir_rejection_pair "outdir containing symlinked PREVIEW_MANIFEST.txt" "$outdir_sym_manifest"
if [ -f "$scratch/manifest-target.txt" ] && [ "$(cat "$scratch/manifest-target.txt")" = "do-not-clobber-manifest-target" ]; then
  pass_test "symlinked PREVIEW_MANIFEST.txt target untouched"
else
  fail_test "symlinked PREVIEW_MANIFEST.txt target untouched"
fi

# Existing non-preview directory containing unrelated user files
existing_user_dir="$scratch/existing-user-dir"
mkdir -p "$existing_user_dir"
printf 'keep-this-user-file-intact\n' > "$existing_user_dir/important.txt"

run_outdir_rejection_pair "existing directory with unrelated important.txt" "$existing_user_dir"
if [ -f "$existing_user_dir/important.txt" ] && [ "$(cat "$existing_user_dir/important.txt")" = "keep-this-user-file-intact" ]; then
  pass_test "existing directory unrelated important.txt preserved untouched"
else
  fail_test "existing directory unrelated important.txt preserved untouched"
fi

# =============================================================================
# 4. Bundle & archive verification contract checks
# =============================================================================
check_pkg_contains() {
  label="$1"
  pattern="$2"
  if grep -Eq "$pattern" "$pkg"; then
    pass_test "package-preview.sh includes $label"
  else
    fail_test "package-preview.sh includes $label"
  fi
}

check_pkg_contains "codesign --verify --deep --strict" 'codesign --verify --deep --strict'
check_pkg_contains "plutil -lint Info.plist validation" 'plutil -lint'
check_pkg_contains "CFBundleIdentifier == com.k9k.app assertion" 'CFBundleIdentifier.*com\.k9k\.app|bundle_id.*com\.k9k\.app'
check_pkg_contains "CFBundleExecutable validation" 'CFBundleExecutable'
check_pkg_contains "Signature=adhoc truthfulness check" 'Signature=adhoc'
check_pkg_contains "Mach-O architecture consistency check" 'Mach-O.*expected_arch|app_arch.*arm64|helper_arch.*arm64'
check_pkg_contains "clean zip unpack verification (ditto -x -k)" 'ditto -x -k'
check_pkg_contains "archive sha256 verification (shasum -a 256 -c)" 'shasum -a 256 -c'
check_pkg_contains "trap cleanup for temporary preview directories" 'trap[[:space:]]+cleanup_preview_tmp[[:space:]]+EXIT'

if grep -Eq 'if[[:space:]]+!.*verify_app_bundle' "$pkg"; then
  fail_test "package-preview.sh does NOT call verify_app_bundle inside 'if !' (would suppress set -e)"
else
  pass_test "package-preview.sh does NOT call verify_app_bundle inside 'if !' (preserves set -e)"
fi

if grep -q 'MACOSX_DEPLOYMENT_TARGET' "$root/Scripts/build-core.sh"; then
  pass_test "Scripts/build-core.sh sets MACOSX_DEPLOYMENT_TARGET"
else
  fail_test "Scripts/build-core.sh sets MACOSX_DEPLOYMENT_TARGET"
fi

if grep -q -- '--verify-archive' "$pkg"; then
  assert_rejected "package-preview.sh --verify-archive rejects missing zip" \
    "$pkg" --verify-archive "$scratch/does-not-exist.zip"

  printf 'not-a-zip\n' > "$scratch/corrupt.zip"
  printf '%s  corrupt.zip\n' "$(shasum -a 256 "$scratch/corrupt.zip" | awk '{print $1}')" > "$scratch/corrupt.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects corrupt zip" \
    "$pkg" --verify-archive "$scratch/corrupt.zip"

  mkdir -p "$scratch/empty-payload/unrelated"
  printf 'hello\n' > "$scratch/empty-payload/unrelated/file.txt"
  ditto -c -k "$scratch/empty-payload" "$scratch/no-app.zip"
  assert_rejected "package-preview.sh --verify-archive rejects zip missing .sha256 sidecar" \
    "$pkg" --verify-archive "$scratch/no-app.zip"
  printf '%s  no-app.zip\n' "$(shasum -a 256 "$scratch/no-app.zip" | awk '{print $1}')" > "$scratch/no-app.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects zip missing K9k.app" \
    "$pkg" --verify-archive "$scratch/no-app.zip"

  # Bad .sha256 digest
  cp "$scratch/no-app.zip" "$scratch/bad-sha.zip"
  printf '0000000000000000000000000000000000000000000000000000000000000000  bad-sha.zip\n' > "$scratch/bad-sha.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects mismatched .sha256 digest" \
    "$pkg" --verify-archive "$scratch/bad-sha.zip"

  # Mismatched filename in .sha256
  cp "$scratch/no-app.zip" "$scratch/wrong-name.zip"
  wrong_sha=$(shasum -a 256 "$scratch/wrong-name.zip" | awk '{print $1}')
  printf '%s  other-archive.zip\n' "$wrong_sha" > "$scratch/wrong-name.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects .sha256 with mismatched filename column" \
    "$pkg" --verify-archive "$scratch/wrong-name.zip"

  # Symlinked .sha256
  cp "$scratch/no-app.zip" "$scratch/sym-sha.zip"
  sym_sha=$(shasum -a 256 "$scratch/sym-sha.zip" | awk '{print $1}')
  printf '%s  sym-sha.zip\n' "$sym_sha" > "$scratch/real-target.sha256"
  ln -s "$scratch/real-target.sha256" "$scratch/sym-sha.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects symlinked .sha256" \
    "$pkg" --verify-archive "$scratch/sym-sha.zip"

  # Tampered zip archive with invalid Info.plist (proves plutil -lint aborts under set -e)
  bad_plist_stage="$scratch/tampered-bad-plist/K9k.app"
  mkdir -p "$bad_plist_stage/Contents/MacOS" "$bad_plist_stage/Contents/Resources"
  cp /usr/bin/true "$bad_plist_stage/Contents/MacOS/K9k"
  cp /usr/bin/true "$bad_plist_stage/Contents/Resources/k9k-core"
  chmod 755 "$bad_plist_stage/Contents/MacOS/K9k" "$bad_plist_stage/Contents/Resources/k9k-core"
  printf 'not-a-valid-plist<<<\n' > "$bad_plist_stage/Contents/Info.plist"
  ditto -c -k --keepParent --norsrc --noextattr "$bad_plist_stage" "$scratch/tampered-bad-plist.zip"
  printf '%s  tampered-bad-plist.zip\n' "$(shasum -a 256 "$scratch/tampered-bad-plist.zip" | awk '{print $1}')" > "$scratch/tampered-bad-plist.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects tampered zip with invalid Info.plist" \
    "$pkg" --verify-archive "$scratch/tampered-bad-plist.zip"

  # Tampered zip archive with valid Info.plist but unsigned Mach-O binaries (proves codesign --verify aborts under set -e)
  unsigned_stage="$scratch/tampered-unsigned/K9k.app"
  mkdir -p "$unsigned_stage/Contents/MacOS" "$unsigned_stage/Contents/Resources"
  cp /usr/bin/true "$unsigned_stage/Contents/MacOS/K9k"
  cp /usr/bin/true "$unsigned_stage/Contents/Resources/k9k-core"
  chmod 755 "$unsigned_stage/Contents/MacOS/K9k" "$unsigned_stage/Contents/Resources/k9k-core"
  codesign --remove-signature "$unsigned_stage/Contents/MacOS/K9k" 2>/dev/null || true
  codesign --remove-signature "$unsigned_stage/Contents/Resources/k9k-core" 2>/dev/null || true
  cat > "$unsigned_stage/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.k9k.app</string>
  <key>CFBundleExecutable</key><string>K9k</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
</dict>
</plist>
EOF
  ditto -c -k --keepParent --norsrc --noextattr "$unsigned_stage" "$scratch/tampered-unsigned.zip"
  printf '%s  tampered-unsigned.zip\n' "$(shasum -a 256 "$scratch/tampered-unsigned.zip" | awk '{print $1}')" > "$scratch/tampered-unsigned.zip.sha256"
  assert_rejected "package-preview.sh --verify-archive rejects tampered zip with unsigned binaries" \
    "$pkg" --verify-archive "$scratch/tampered-unsigned.zip"
fi

# =============================================================================
# 5. Scripts/qualify-preview-archive.sh syntax, dry-run, and negative path guards
# =============================================================================
qual="$root/Scripts/qualify-preview-archive.sh"
if [ -f "$qual" ] && sh -n "$qual"; then
  pass_test "Scripts/qualify-preview-archive.sh passes POSIX sh -n syntax check"
else
  fail_test "Scripts/qualify-preview-archive.sh passes POSIX sh -n syntax check"
fi

assert_ok "qualify-preview-archive.sh --dry-run succeeds on synthetic archive path" \
  sh "$qual" --dry-run "$scratch/sample-preview.zip"
if grep -Fq '1. SHA-256' "$scratch/last.out" \
  && grep -Fq '7. Full Swift' "$scratch/last.out" \
  && grep -qi 'ad-hoc' "$scratch/last.out"; then
  pass_test "qualify-preview-archive.sh --dry-run prints 7-gate plan and ad-hoc signing disclosure"
else
  fail_test "qualify-preview-archive.sh --dry-run prints 7-gate plan and ad-hoc signing disclosure"
fi

assert_ok "qualify-preview-archive.sh --dry-run accepts all optional qualification flags" \
  sh "$qual" --dry-run --expect-arch arm64 --expect-vcs-rev deadbeef --require-clean-vcs --skip-swift-harnesses --allow-missing-sha256 "$scratch/sample-preview.zip"

assert_rejected "qualify-preview-archive.sh --dry-run rejects missing archive argument" \
  sh "$qual" --dry-run

assert_rejected "qualify-preview-archive.sh --dry-run rejects explicit empty archive argument" \
  sh "$qual" --dry-run ""

assert_rejected "qualify-preview-archive.sh --dry-run rejects invalid --expect-arch" \
  sh "$qual" --dry-run --expect-arch ppc64 "$scratch/sample-preview.zip"

assert_rejected "qualify-preview-archive.sh --dry-run rejects non-hex --expect-vcs-rev" \
  sh "$qual" --dry-run --expect-vcs-rev zzzz "$scratch/sample-preview.zip"

assert_rejected "qualify-preview-archive.sh --dry-run rejects too-short --expect-vcs-rev" \
  sh "$qual" --dry-run --expect-vcs-rev abc "$scratch/sample-preview.zip"

printf 'dummy-zip-target\n' > "$scratch/qual-target.zip"
ln -s "$scratch/qual-target.zip" "$scratch/qual-sym.zip"
assert_rejected "qualify-preview-archive.sh --dry-run rejects symlinked zip path" \
  sh "$qual" --dry-run "$scratch/qual-sym.zip"

printf '0000000000000000000000000000000000000000000000000000000000000000  qual-target.zip\n' > "$scratch/qual-real.sha256"
ln -s "$scratch/qual-real.sha256" "$scratch/qual-target.zip.sha256"
assert_rejected "qualify-preview-archive.sh --dry-run rejects symlinked .sha256 sidecar" \
  sh "$qual" --dry-run "$scratch/qual-target.zip"

assert_rejected "qualify-preview-archive.sh --dry-run rejects ~/.kube archive path" \
  sh "$qual" --dry-run "$HOME/.kube/preview.zip"

if grep -Eq 'if[[:space:]]+!.*gate_' "$qual"; then
  fail_test "qualify-preview-archive.sh does NOT call gate functions inside 'if !' (would suppress set -e)"
else
  pass_test "qualify-preview-archive.sh does NOT call gate functions inside 'if !' (preserves set -e)"
fi

# Offline Gate 1–3 archive tamper rejections (zero build/go/xcrun sentinel calls)
qual_no_sha="$scratch/qual-no-sha.zip"
cp "$scratch/no-app.zip" "$qual_no_sha"
assert_rejected "qualify-preview-archive.sh Gate 1 rejects zip missing .sha256 sidecar" \
  sh "$qual" --skip-swift-harnesses "$qual_no_sha"
if grep -Fq 'Gate 1 failed:' "$scratch/last.err"; then
  pass_test "qualify-preview-archive.sh missing .sha256 error attributed to Gate 1"
else
  fail_test "qualify-preview-archive.sh missing .sha256 error attributed to Gate 1"
fi

qual_bad_sha="$scratch/qual-bad-sha.zip"
cp "$scratch/no-app.zip" "$qual_bad_sha"
printf '0000000000000000000000000000000000000000000000000000000000000000  qual-bad-sha.zip\n' > "$qual_bad_sha.sha256"
assert_rejected "qualify-preview-archive.sh Gate 1 rejects mismatched .sha256 digest" \
  sh "$qual" --skip-swift-harnesses "$qual_bad_sha"

qual_esc_stage="$scratch/qual-escape-stage/K9k.app"
mkdir -p "$qual_esc_stage/Contents/MacOS" "$qual_esc_stage/Contents/Resources"
ln -s /etc/hosts "$qual_esc_stage/Contents/escape-link"
qual_esc_zip="$scratch/qual-escape.zip"
ditto -c -k --keepParent --norsrc --noextattr "$qual_esc_stage" "$qual_esc_zip"
printf '%s  qual-escape.zip\n' "$(shasum -a 256 "$qual_esc_zip" | awk '{print $1}')" > "$qual_esc_zip.sha256"
assert_rejected "qualify-preview-archive.sh Gate 2 rejects zip containing escaping symlink inside K9k.app" \
  sh "$qual" --skip-swift-harnesses "$qual_esc_zip"
if grep -Fq 'Gate 2 failed:' "$scratch/last.err"; then
  pass_test "qualify-preview-archive.sh escaping symlink error attributed to Gate 2"
else
  fail_test "qualify-preview-archive.sh escaping symlink error attributed to Gate 2"
fi

qual_bad_plist="$scratch/qual-bad-plist.zip"
cp "$scratch/tampered-bad-plist.zip" "$qual_bad_plist"
printf '%s  qual-bad-plist.zip\n' "$(shasum -a 256 "$qual_bad_plist" | awk '{print $1}')" > "$qual_bad_plist.sha256"
assert_rejected "qualify-preview-archive.sh Gate 3 rejects zip with invalid Info.plist" \
  sh "$qual" --skip-swift-harnesses "$qual_bad_plist"

qual_wrong_id_stage="$scratch/qual-wrong-id-stage/K9k.app"
mkdir -p "$qual_wrong_id_stage/Contents/MacOS" "$qual_wrong_id_stage/Contents/Resources"
cat > "$qual_wrong_id_stage/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.example.wrong</string>
  <key>CFBundleExecutable</key><string>K9k</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
</dict>
</plist>
EOF
qual_wrong_id_zip="$scratch/qual-wrong-id.zip"
ditto -c -k --keepParent --norsrc --noextattr "$qual_wrong_id_stage" "$qual_wrong_id_zip"
printf '%s  qual-wrong-id.zip\n' "$(shasum -a 256 "$qual_wrong_id_zip" | awk '{print $1}')" > "$qual_wrong_id_zip.sha256"
assert_rejected "qualify-preview-archive.sh Gate 3 rejects zip with unexpected CFBundleIdentifier" \
  sh "$qual" --skip-swift-harnesses "$qual_wrong_id_zip"
if grep -Fq 'Gate 3 failed:' "$scratch/last.err"; then
  pass_test "qualify-preview-archive.sh unexpected CFBundleIdentifier error attributed to Gate 3"
else
  fail_test "qualify-preview-archive.sh unexpected CFBundleIdentifier error attributed to Gate 3"
fi

# =============================================================================
# 6. Release packaging, signing/notarization & lifecycle offline guards
# =============================================================================
notarize_script="$root/Scripts/notarize.sh"
release_script="$root/Scripts/package-release.sh"
entitlements_plist="$root/K9k/K9k.entitlements"

for extra_script in \
  "$notarize_script" \
  "$release_script" \
  "$root/Scripts/build-core.sh" \
  "$root/Scripts/test-disposable-quit-cleanup.sh"
do
  rel_script="${extra_script#"$root"/}"
  if [ -f "$extra_script" ] && sh -n "$extra_script"; then
    pass_test "$rel_script passes POSIX sh -n syntax check"
  else
    fail_test "$rel_script passes POSIX sh -n syntax check"
  fi
done

if [ -f "$entitlements_plist" ] && plutil -lint "$entitlements_plist" >/dev/null 2>&1; then
  pass_test "K9k/K9k.entitlements passes plutil -lint validation"
else
  fail_test "K9k/K9k.entitlements passes plutil -lint validation"
fi

# Dedicated sentinel bin for notarize.sh negative tests so codesign/spctl are also
# proven never to run when arguments, credentials, bundle, or helper are invalid.
mkdir -p "$scratch/notarize-stub-bin"
for ntool in codesign spctl; do
  cat > "$scratch/notarize-stub-bin/$ntool" <<EOF
#!/bin/sh
printf '%s %s\n' "$ntool" "\$*" >> "$sentinel_log"
exit 99
EOF
  chmod +x "$scratch/notarize-stub-bin/$ntool"
done

assert_rejected "notarize.sh rejects missing K9k.app argument" \
  env PATH="$scratch/notarize-stub-bin:$PATH" \
  "$notarize_script"

assert_rejected "notarize.sh rejects missing signing/notarization env vars" \
  env -u DEVELOPER_ID_APPLICATION -u APPLE_ID -u APPLE_TEAM_ID -u APPLE_APP_PASSWORD \
  PATH="$scratch/notarize-stub-bin:$PATH" \
  "$notarize_script" "$scratch/missing-K9k.app"

assert_rejected "notarize.sh rejects missing app bundle path before invoking codesign/xcrun" \
  env PATH="$scratch/notarize-stub-bin:$PATH" \
  DEVELOPER_ID_APPLICATION="Developer ID Application: Synthetic Test (0000000000)" \
  APPLE_ID="synthetic@example.invalid" \
  APPLE_TEAM_ID="0000000000" \
  APPLE_APP_PASSWORD="synthetic-not-a-password" \
  "$notarize_script" "$scratch/missing-K9k.app"

empty_notarize_app="$scratch/empty-notarize-K9k.app"
mkdir -p "$empty_notarize_app/Contents/Resources"
assert_rejected "notarize.sh rejects app bundle missing executable k9k-core before invoking codesign/xcrun" \
  env PATH="$scratch/notarize-stub-bin:$PATH" \
  DEVELOPER_ID_APPLICATION="Developer ID Application: Synthetic Test (0000000000)" \
  APPLE_ID="synthetic@example.invalid" \
  APPLE_TEAM_ID="0000000000" \
  APPLE_APP_PASSWORD="synthetic-not-a-password" \
  "$notarize_script" "$empty_notarize_app"

# shellcheck disable=SC2016
if ruby -e '
  text = File.read(ARGV[0])
  helper_idx = text.index(/codesign\s+--force\s+--timestamp\s+--options\s+runtime(?:[^\n]|\\\n)*k9k-core/)
  app_idx = text.index(/codesign\s+--force\s+--timestamp\s+--options\s+runtime(?:[^\n]|\\\n)*--entitlements(?:[^\n]|\\\n)*K9k\.entitlements/)
  abort("notarize.sh missing inside-out helper-before-app hardened runtime signing") unless helper_idx && app_idx && helper_idx < app_idx
  required = [
    "codesign --verify --deep --strict",
    "xcrun notarytool submit",
    "--keychain-profile",
    "xcrun stapler staple",
    "xcrun stapler validate",
    "spctl --assess --type execute"
  ]
  missing = required.reject { |tok| text.include?(tok) }
  abort("notarize.sh missing required commands: #{missing.join(", ")}") unless missing.empty?
  if text.include?("--password \"$APPLE_APP_PASSWORD\"")
    abort("notarize.sh must not pass APPLE_APP_PASSWORD via CLI argv")
  end
' "$notarize_script"; then
  pass_test "Scripts/notarize.sh enforces inside-out hardened runtime signing, notarytool, stapler, and spctl"
else
  fail_test "Scripts/notarize.sh enforces inside-out hardened runtime signing, notarytool, stapler, and spctl"
fi

# Verify shared path-guard rejects real-account ~/.kube even when HOME is overridden (CI-02)
# and rejects symlinked parent directories / sym/../real traversal (CI-18).
real_acct_home=$(ruby "$root/Scripts/lib/path-guard.rb" real-home)
mkdir -p "$scratch/fake-home" "$scratch/real-parent"
ln -s "$scratch/real-parent" "$scratch/sym-parent"
printf '#!/bin/sh\nexit 0\n' > "$scratch/real-parent/helper"
chmod 755 "$scratch/real-parent/helper"

assert_rejected "package-preview.sh --dry-run refuses real-account ~/.kube even when HOME is overridden" \
  env HOME="$scratch/fake-home" "$pkg" --dry-run "$real_acct_home/.kube/preview"
assert_rejected "qualify-preview-archive.sh --dry-run refuses real-account ~/.kube even when HOME is overridden" \
  env HOME="$scratch/fake-home" sh "$qual" --dry-run "$real_acct_home/.kube/preview.zip"
assert_rejected "path-guard.rb refuses real-account ~/.kube executable even when HOME is overridden" \
  env HOME="$scratch/fake-home" ruby "$root/Scripts/lib/path-guard.rb" validate-executable "$real_acct_home/.kube/k9k-core" "K9K_CORE_PATH"
assert_rejected "path-guard.rb refuses executable under symlinked parent directory" \
  ruby "$root/Scripts/lib/path-guard.rb" validate-executable "$scratch/sym-parent/helper" "K9K_CORE_PATH"
assert_rejected "path-guard.rb refuses executable via sym-parent/../real-parent traversal" \
  ruby "$root/Scripts/lib/path-guard.rb" validate-executable "$scratch/sym-parent/../real-parent/helper" "K9K_CORE_PATH"

assert_rejected "package-release.sh rejects missing version argument" \
  "$release_script"

assert_rejected "package-release.sh rejects invalid version string" \
  "$release_script" "not-a-version" "$scratch/rel-dist"

assert_rejected "package-release.sh rejects incomplete semver v1.2" \
  "$release_script" "v1.2" "$scratch/rel-dist"

# shellcheck disable=SC2016
if grep -Fq 'codesign --verify --deep --strict' "$release_script" \
  && grep -Fq 'NOTARIZE:-' "$release_script" \
  && grep -Fq 'Scripts/notarize.sh' "$release_script" \
  && grep -Fq 'HOME="$smoke_dir"' "$release_script"; then
  pass_test "Scripts/package-release.sh preserves codesign verification, isolated smoke test, and conditional NOTARIZE hook"
else
  fail_test "Scripts/package-release.sh preserves codesign verification, isolated smoke test, and conditional NOTARIZE hook"
fi

printf '\nPreview safety QA summary: %d passed, %d failed\n' "$passed" "$failed"
if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
