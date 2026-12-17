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

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-safety.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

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

  if grep -Eq 'xattr\b|com\.apple\.quarantine|spctl[[:space:]]+--master-disable' "$doc"; then
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md contains NO quarantine/Gatekeeper bypass advice (xattr / com.apple.quarantine / spctl --master-disable)"
  else
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md contains NO quarantine/Gatekeeper bypass advice"
  fi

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

  if grep -q 'HOME=' "$doc" \
    && grep -q 'XDG_CONFIG_HOME=' "$doc" \
    && grep -q 'KUBECONFIG=""' "$doc" \
    && grep -q 'K9K_DISPOSABLE_ONLY=1' "$doc" \
    && grep -q -- '--disposable-only' "$doc"; then
    pass_test "Docs/LOCAL_PREVIEW_DEMO.md specifies explicit isolated launch (HOME, XDG_CONFIG_HOME, KUBECONFIG=\"\", K9K_DISPOSABLE_ONLY=1, --disposable-only)"
  else
    fail_test "Docs/LOCAL_PREVIEW_DEMO.md specifies explicit isolated launch (HOME, XDG_CONFIG_HOME, KUBECONFIG=\"\", K9K_DISPOSABLE_ONLY=1, --disposable-only)"
  fi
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

if grep -q -- '--verify-archive' "$pkg"; then
  assert_rejected "package-preview.sh --verify-archive rejects missing zip" \
    "$pkg" --verify-archive "$scratch/does-not-exist.zip"

  printf 'not-a-zip\n' > "$scratch/corrupt.zip"
  assert_rejected "package-preview.sh --verify-archive rejects corrupt zip" \
    "$pkg" --verify-archive "$scratch/corrupt.zip"

  mkdir -p "$scratch/empty-payload/unrelated"
  printf 'hello\n' > "$scratch/empty-payload/unrelated/file.txt"
  ditto -c -k "$scratch/empty-payload" "$scratch/no-app.zip"
  assert_rejected "package-preview.sh --verify-archive rejects zip missing K9k.app" \
    "$pkg" --verify-archive "$scratch/no-app.zip"
fi

printf '\nPreview safety QA summary: %d passed, %d failed\n' "$passed" "$failed"
if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
