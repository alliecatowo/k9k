#!/bin/sh
# Standalone, strictly offline 7-gate qualification suite for a packaged K9k
# macOS preview zip archive (`K9k-preview-macos-<arch>.zip`).
#
# Guarantees:
# - Never modifies the input archive, its sidecar `.sha256`, or `.local/`.
# - Rejects symlinked archives/checksums and any path inside ~/.kube.
# - Uses a single private temp directory (`umask 077`) removed on EXIT/HUP/INT/TERM.
# - Never reads personal kubeconfigs or preferences, never connects to clusters,
#   never launches visible GUI windows, and truthfully discloses ad-hoc signing.
#
# Usage:
#   Scripts/qualify-preview-archive.sh \
#     [--dry-run] \
#     [--expect-arch arm64|x86_64] \
#     [--expect-vcs-rev <sha-prefix>] \
#     [--require-clean-vcs] \
#     [--skip-swift-harnesses] \
#     [--allow-missing-sha256] \
#     <path-to-preview.zip>
set -eu

umask 077

usage() {
  cat >&2 <<'EOF'
Usage: Scripts/qualify-preview-archive.sh [options] <path-to-preview.zip>
Options:
  --dry-run                    Validate args/path guards and print the 7-gate plan
  --expect-arch arm64|x86_64   Required Mach-O architecture (default: host uname -m)
  --expect-vcs-rev <prefix>    Require bundled k9k-core vcs.revision prefix match
  --require-clean-vcs          Require vcs.modified!=true, matching minos, and zero host/Users debug paths
  --skip-swift-harnesses       Skip Gate 7 Swift ClusterStore + headless SwiftUI harnesses
  --allow-missing-sha256       Allow missing <zip>.sha256 sidecar (still rejects invalid/symlinked .sha256)
EOF
}

dry_run=false
expected_arch=$(uname -m)
expect_vcs_rev=""
require_clean_vcs=false
skip_swift_harnesses=false
allow_missing_sha256=false
zip_input=""
saw_zip=false

scratch=""
cleanup() {
  if [ -n "$scratch" ]; then
    rm -rf "$scratch"
  fi
}
trap cleanup EXIT HUP INT TERM

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      dry_run=true
      shift
      ;;
    --expect-arch)
      shift
      if [ "$#" -eq 0 ]; then
        echo "qualify-preview-archive: --expect-arch requires arm64 or x86_64" >&2
        exit 1
      fi
      expected_arch="$1"
      shift
      ;;
    --expect-arch=*)
      expected_arch="${1#*=}"
      shift
      ;;
    --expect-vcs-rev)
      shift
      if [ "$#" -eq 0 ]; then
        echo "qualify-preview-archive: --expect-vcs-rev requires a hex SHA prefix" >&2
        exit 1
      fi
      expect_vcs_rev="$1"
      shift
      ;;
    --expect-vcs-rev=*)
      expect_vcs_rev="${1#*=}"
      shift
      ;;
    --require-clean-vcs)
      require_clean_vcs=true
      shift
      ;;
    --skip-swift-harnesses)
      skip_swift_harnesses=true
      shift
      ;;
    --allow-missing-sha256)
      allow_missing_sha256=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        if [ "$saw_zip" = "true" ]; then
          echo "qualify-preview-archive: unexpected extra positional argument: $1" >&2
          exit 1
        fi
        saw_zip=true
        zip_input="$1"
        shift
      done
      ;;
    -*)
      echo "qualify-preview-archive: unknown option: $1" >&2
      usage
      exit 1
      ;;
    *)
      if [ "$saw_zip" = "true" ]; then
        echo "qualify-preview-archive: unexpected extra positional argument: $1" >&2
        exit 1
      fi
      saw_zip=true
      zip_input="$1"
      shift
      ;;
  esac
done

if [ "$saw_zip" != "true" ] || [ -z "$zip_input" ]; then
  echo "qualify-preview-archive: preview zip archive path is required" >&2
  usage
  exit 1
fi

case "$expected_arch" in
  arm64) expected_goarch="arm64" ;;
  x86_64) expected_goarch="amd64" ;;
  *)
    echo "qualify-preview-archive: unsupported --expect-arch '$expected_arch' (must be arm64 or x86_64)" >&2
    exit 1
    ;;
esac

if [ -n "$expect_vcs_rev" ]; then
  case "$expect_vcs_rev" in
    *[!0-9a-fA-F]*)
      echo "qualify-preview-archive: --expect-vcs-rev must be hexadecimal: '$expect_vcs_rev'" >&2
      exit 1
      ;;
  esac
  if [ "${#expect_vcs_rev}" -lt 4 ] || [ "${#expect_vcs_rev}" -gt 64 ]; then
    echo "qualify-preview-archive: --expect-vcs-rev must be 4-64 hex characters: '$expect_vcs_rev'" >&2
    exit 1
  fi
fi

if ! command -v ruby >/dev/null 2>&1; then
  echo "qualify-preview-archive: ruby is required for path safety and offline qualification" >&2
  exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

# Validate input archive path strictly before any work (including --dry-run):
# rejects symlinks on the zip, its parent components, or its .sha256 sidecar,
# and refuses any path inside $HOME/.kube or the real account ~/.kube without
# ever stat'ing the real account's ~/.kube directory.
validate_archive_path() {
  ruby -e '
    raw_zip, mode = ARGV
    def fail_path(msg)
      warn "qualify-preview-archive: #{msg}"
      exit 1
    end

    fail_path("Archive path must not be empty.") if raw_zip.nil? || raw_zip.strip.empty?
    fail_path("Archive path must not contain colon-delimited entries.") if raw_zip.include?(":")
    fail_path("Archive path contains invalid characters.") if raw_zip.match?(/[\0\r\n]/)

    def strip_os_root_symlink(path)
      [%w[/tmp private/tmp /private/tmp], %w[/var private/var /private/var]].each do |link, target, repl|
        next unless File.symlink?(link) && File.readlink(link) == target
        return repl if path == link
        return "#{repl}#{path[link.length..]}" if path.start_with?("#{link}/")
      end
      path
    end

    def canonical_without_touching_missing(path)
      expanded = File.expand_path(path)
      tail = []
      cursor = expanded
      until File.exist?(cursor) || File.symlink?(cursor)
        parent = File.dirname(cursor)
        break if parent == cursor
        tail.unshift(File.basename(cursor))
        cursor = parent
      end
      base = File.exist?(cursor) ? File.realpath(cursor) : strip_os_root_symlink(cursor)
      tail.empty? ? base : File.join(base, *tail)
    end

    def within?(cand, dir)
      cand == dir || cand.start_with?("#{dir}/")
    end

    # Reject lexical ~/.kube paths immediately (never stat/realpath on ~/.kube).
    lexical_zip = strip_os_root_symlink(File.expand_path(raw_zip))
    homes = [ENV["HOME"], Dir.home].compact.reject(&:empty?).uniq
    homes.each do |h|
      lexical_kube = File.join(strip_os_root_symlink(File.expand_path(h)), ".kube")
      if within?(lexical_zip, lexical_kube)
        fail_path("Refusing archive path inside ~/.kube: #{raw_zip}")
      end
    end

    uncollapsed = raw_zip.start_with?("/") ? strip_os_root_symlink(raw_zip) : File.join(strip_os_root_symlink(Dir.pwd), raw_zip)
    stack = []
    uncollapsed.split("/").each do |seg|
      next if seg.empty? || seg == "."
      if seg == ".."
        stack.pop
        next
      end
      stack << seg
      cur = "/#{stack.join("/")}"
      begin
        stat = File.lstat(cur)
        fail_path("Refusing symlink path component in archive path: #{cur}") if stat.symlink?
      rescue Errno::ENOENT
        next
      end
    end

    fail_path("Refusing symlinked archive file: #{raw_zip}") if File.symlink?(raw_zip)
    sha_candidate = "#{raw_zip}.sha256"
    fail_path("Refusing symlinked checksum file: #{sha_candidate}") if File.symlink?(sha_candidate)

    canonical_zip = canonical_without_touching_missing(raw_zip)
    homes.each do |h|
      lexical_kube = File.join(strip_os_root_symlink(File.expand_path(h)), ".kube")
      if within?(canonical_zip, lexical_kube)
        fail_path("Refusing archive path resolving inside ~/.kube: #{raw_zip}")
      end
    end

    if mode == "run"
      fail_path("Archive file not found: #{raw_zip}") unless File.exist?(raw_zip)
      stat = File.lstat(raw_zip)
      fail_path("Refusing symlinked archive file: #{raw_zip}") if stat.symlink?
      fail_path("Archive path is not a regular file: #{raw_zip}") unless stat.file?
      puts File.realpath(raw_zip)
    else
      puts lexical_zip
    end
  ' "$zip_input" "$1"
}

if [ "$dry_run" = "true" ]; then
  validated_display=$(validate_archive_path "dry-run")
  cat <<EOF
[dry-run] K9k Preview Archive Qualification Plan (zero builds, zero binaries launched)
  archive:               $validated_display
  expected_arch:         $expected_arch (GOARCH=$expected_goarch)
  expect_vcs_rev:        ${expect_vcs_rev:-<any>}
  require_clean_vcs:     $require_clean_vcs
  allow_missing_sha256:  $allow_missing_sha256
  skip_swift_harnesses:  $skip_swift_harnesses
  signing_expectation:   strict locally ad-hoc signature ONLY (Signature=adhoc; TeamIdentifier=not set; NOT Developer ID / NOT notarized)
  gates:
    1. SHA-256 Checksum verification (<zip>.sha256 single entry + basename match + shasum -a 256 -c)
    2. Clean Unpack (ditto -x -k) & K9k.app Symlink Escape Audit
    3. Info.plist Completeness (plutil -lint + CFBundleIdentifier/Executable/PackageType/Version/LSMinimumSystemVersion)
    4. Mach-O Architecture (file + lipo), otool -L Hygiene & Go Buildinfo (go version -m + LC_BUILD_VERSION minos)
    5. Strict Ad-Hoc Signature Verification (codesign --verify --strict helper & --deep --strict K9k.app)
    6. Direct NDJSON Bundled-Helper Isolation & Read-Only Guard Suite (K9K_DISPOSABLE_ONLY=1, decoy/symlink/external/exec/proxy/read_only + canary leak audit)
    7. Full Swift ClusterStore + Headless SwiftUI Qualification (K9K_CORE_PATH=<unpacked k9k-core> test-onboarding-recovery.sh & test-macos-ui-harness.sh)
EOF
  exit 0
fi

zip_abs=$(validate_archive_path "run")
zip_dir=$(dirname -- "$zip_abs")
zip_base=$(basename -- "$zip_abs")

scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-qualify-preview.XXXXXX")

archive_sha256=""
app_bundle=""
bundle_id=""
bundle_exec=""
bundle_pkg_type=""
bundle_short_ver=""
bundle_ver=""
bundle_min_macos=""
app_bin=""
bundled_helper=""
app_bin_sha256=""
helper_sha256=""
app_minos=""
helper_minos=""
vcs_rev="unavailable"
vcs_modified="unavailable"
app_team_id="not set"
app_cdhash="unknown"
helper_cdhash="unknown"

gate1_status="PENDING"
gate2_status="PENDING"
gate3_status="PENDING"
gate4_status="PENDING"
gate5_status="PENDING"
gate6_status="PENDING"
gate7_status="PENDING"

# =============================================================================
# Gate 1: SHA-256 Checksum
# =============================================================================
gate_1_sha256() {
  sha_file="${zip_abs}.sha256"
  if [ -L "$sha_file" ]; then
    echo "Gate 1 failed: refusing symlinked checksum file: $sha_file" >&2
    exit 1
  fi
  if [ ! -e "$sha_file" ]; then
    if [ "$allow_missing_sha256" = "true" ]; then
      archive_sha256=$(shasum -a 256 "$zip_abs" | awk '{print $1}')
      gate1_status="SKIPPED (--allow-missing-sha256)"
      return 0
    fi
    echo "Gate 1 failed: missing required checksum file $sha_file (pass --allow-missing-sha256 to override)" >&2
    exit 1
  fi
  if [ ! -f "$sha_file" ]; then
    echo "Gate 1 failed: checksum path is not a regular file: $sha_file" >&2
    exit 1
  fi
  ruby -e '
    sha_path, expected_name = ARGV
    lines = File.readlines(sha_path, chomp: true).reject(&:empty?)
    if lines.length != 1
      warn "Gate 1 failed: expected exactly 1 checksum entry in #{sha_path}, got #{lines.length}"
      exit 1
    end
    m = /\A([0-9a-fA-F]{64}) [ *](.+)\z/.match(lines.first)
    unless m
      warn "Gate 1 failed: malformed SHA-256 line in #{sha_path}"
      exit 1
    end
    if m[2] != expected_name
      warn "Gate 1 failed: checksum filename mismatch: recorded #{m[2].inspect}, expected #{expected_name.inspect}"
      exit 1
    end
  ' "$sha_file" "$zip_base"
  (cd "$zip_dir" && shasum -a 256 -c "${zip_base}.sha256" >/dev/null)
  archive_sha256=$(shasum -a 256 "$zip_abs" | awk '{print $1}')
  gate1_status="PASSED"
}

# =============================================================================
# Gate 2: Clean Unpack & Symlink Escape Audit
# =============================================================================
gate_2_unpack_and_symlink_audit() {
  unpack_dir="$scratch/unpack"
  mkdir -p "$unpack_dir"
  ditto -x -k "$zip_abs" "$unpack_dir"
  app_bundle="$unpack_dir/K9k.app"
  if [ -L "$app_bundle" ] || [ ! -d "$app_bundle" ]; then
    echo "Gate 2 failed: unpacked archive missing non-symlink K9k.app directory" >&2
    exit 1
  fi
  ruby -rfind -e '
    unpack_dir, app_dir = ARGV
    real_unpack = File.realpath(unpack_dir)
    real_app = File.realpath(app_dir)

    def within?(cand, dir)
      cand == dir || cand.start_with?("#{dir}/")
    end

    audit_tree = lambda do |root_path, real_boundary, label|
      Find.find(root_path) do |entry|
        next unless File.symlink?(entry)
        target = File.readlink(entry)
        if target.start_with?("/")
          warn "Gate 2 failed: absolute symlink inside #{label}: #{entry} -> #{target}"
          exit 1
        end
        expanded = File.expand_path(target, File.dirname(entry))
        unless within?(expanded, real_boundary)
          warn "Gate 2 failed: symlink escapes #{label}: #{entry} -> #{target}"
          exit 1
        end
        unless File.exist?(entry)
          warn "Gate 2 failed: dangling symlink inside #{label}: #{entry} -> #{target}"
          exit 1
        end
        resolved = File.realpath(entry)
        unless within?(resolved, real_boundary)
          warn "Gate 2 failed: symlink resolves outside #{label}: #{entry} -> #{resolved}"
          exit 1
        end
      end
    end

    audit_tree.call(unpack_dir, real_unpack, "unpacked archive")
    audit_tree.call(app_dir, real_app, "K9k.app")
  ' "$unpack_dir" "$app_bundle"
  gate2_status="PASSED"
}

# =============================================================================
# Gate 3: Info.plist Completeness
# =============================================================================
gate_3_info_plist() {
  info_plist="$app_bundle/Contents/Info.plist"
  if [ -L "$info_plist" ] || [ ! -f "$info_plist" ]; then
    echo "Gate 3 failed: missing non-symlink Info.plist at $info_plist" >&2
    exit 1
  fi
  plutil -lint "$info_plist" >/dev/null
  bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info_plist")
  bundle_exec=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$info_plist")
  bundle_pkg_type=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$info_plist")
  bundle_short_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist")
  bundle_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$info_plist")
  bundle_min_macos=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$info_plist")

  if [ "$bundle_id" != "com.k9k.app" ]; then
    echo "Gate 3 failed: CFBundleIdentifier='$bundle_id', expected 'com.k9k.app'" >&2
    exit 1
  fi
  if [ "$bundle_exec" != "K9k" ]; then
    echo "Gate 3 failed: CFBundleExecutable='$bundle_exec', expected 'K9k'" >&2
    exit 1
  fi
  if [ "$bundle_pkg_type" != "APPL" ]; then
    echo "Gate 3 failed: CFBundlePackageType='$bundle_pkg_type', expected 'APPL'" >&2
    exit 1
  fi
  if [ -z "$bundle_short_ver" ] || [ -z "$bundle_ver" ] || [ -z "$bundle_min_macos" ]; then
    echo "Gate 3 failed: Info.plist missing required non-empty version or LSMinimumSystemVersion" >&2
    exit 1
  fi
  gate3_status="PASSED"
}

# =============================================================================
# Gate 4: Mach-O, otool -L Hygiene & Go Buildinfo (go version -m)
# =============================================================================
verify_macho_and_otool() {
  target_bin="$1"
  if [ -L "$target_bin" ] || [ ! -f "$target_bin" ] || [ ! -x "$target_bin" ]; then
    echo "Gate 4 failed: missing non-symlink executable: $target_bin" >&2
    exit 1
  fi
  file_desc=$(file -b "$target_bin")
  if ! printf '%s\n' "$file_desc" | grep -Eq "Mach-O.*${expected_arch}"; then
    echo "Gate 4 failed: Mach-O file check mismatch on $target_bin: expected $expected_arch, got $file_desc" >&2
    exit 1
  fi
  lipo_archs=$(lipo -archs "$target_bin")
  case " $lipo_archs " in
    *" $expected_arch "*) ;;
    *)
      echo "Gate 4 failed: lipo -archs mismatch on $target_bin: expected $expected_arch, got '$lipo_archs'" >&2
      exit 1
      ;;
  esac
  otool_out=$(otool -L "$target_bin")
  ruby -e '
    bin_path, app_dir, out = ARGV
    real_frameworks = File.join(File.realpath(app_dir), "Contents", "Frameworks")
    bin_dir = File.dirname(File.realpath(bin_path))

    def within?(cand, dir)
      cand == dir || cand.start_with?("#{dir}/")
    end

    lines = out.lines.drop(1)
    if lines.empty?
      warn "Gate 4 failed: otool -L returned no linked libraries for #{bin_path}"
      exit 1
    end

    lines.each do |raw|
      lib = raw.strip.sub(/\s+\(compatibility version.*\z/, "")
      next if lib.empty?
      if lib.start_with?("/System/Library/", "/usr/lib/")
        if lib.split("/").include?("..")
          warn "Gate 4 failed: disallowed path traversal in linked library for #{bin_path}: #{lib}"
          exit 1
        end
        next
      end
      if lib.start_with?("@rpath/")
        rel = lib.delete_prefix("@rpath/")
        cand = File.expand_path(rel, real_frameworks)
        unless File.exist?(cand) && within?(File.realpath(cand), real_frameworks)
          warn "Gate 4 failed: @rpath library does not resolve inside K9k.app/Contents/Frameworks: #{lib}"
          exit 1
        end
        next
      end
      if lib.start_with?("@executable_path/")
        rel = lib.delete_prefix("@executable_path/")
        cand = File.expand_path(rel, bin_dir)
        unless File.exist?(cand) && within?(File.realpath(cand), real_frameworks)
          warn "Gate 4 failed: @executable_path library does not resolve inside K9k.app/Contents/Frameworks: #{lib}"
          exit 1
        end
        next
      end
      warn "Gate 4 failed: disallowed dynamic library reference in #{bin_path}: #{lib}"
      exit 1
    end
  ' "$target_bin" "$app_bundle" "$otool_out"
}

gate_4_macho_otool_and_buildinfo() {
  app_bin="$app_bundle/Contents/MacOS/K9k"
  bundled_helper="$app_bundle/Contents/Resources/k9k-core"

  verify_macho_and_otool "$app_bin"
  verify_macho_and_otool "$bundled_helper"

  go_mod_info=$(go version -m "$bundled_helper")
  ruby -e '
    info, expected_goarch, out_file = ARGV
    mod_path = nil
    build = {}
    info.each_line do |raw|
      fields = raw.strip.split(/\s+/)
      next if fields.length < 2
      if fields[0] == "mod"
        mod_path = fields[1]
      elsif fields[0] == "build"
        k, v = fields[1].split("=", 2)
        build[k] = v || ""
      end
    end
    if mod_path != "github.com/k9k-app/k9k/backend"
      warn "Gate 4 failed: unexpected Go module #{mod_path.inspect}, expected github.com/k9k-app/k9k/backend"
      exit 1
    end
    if build["GOOS"] != "darwin"
      warn "Gate 4 failed: unexpected Go GOOS=#{build["GOOS"].inspect}, expected darwin"
      exit 1
    end
    if build["GOARCH"] != expected_goarch
      warn "Gate 4 failed: unexpected Go GOARCH=#{build["GOARCH"].inspect}, expected #{expected_goarch}"
      exit 1
    end
    if build["-trimpath"] != "true"
      warn "Gate 4 failed: bundled k9k-core missing -trimpath=true (got #{build["-trimpath"].inspect})"
      exit 1
    end
    vcs_rev = build["vcs.revision"].to_s.empty? ? "unavailable" : build["vcs.revision"]
    vcs_mod = build["vcs.modified"].to_s.empty? ? "unavailable" : build["vcs.modified"]
    File.write(out_file, "#{vcs_rev}\n#{vcs_mod}\n")
  ' "$go_mod_info" "$expected_goarch" "$scratch/go-buildinfo.txt"

  vcs_rev=$(sed -n '1p' "$scratch/go-buildinfo.txt")
  vcs_modified=$(sed -n '2p' "$scratch/go-buildinfo.txt")

  app_minos=$(otool -l "$app_bin" | awk '/cmd LC_BUILD_VERSION/{in_bv=1; next} in_bv && $1=="minos"{print $2; exit}')
  helper_minos=$(otool -l "$bundled_helper" | awk '/cmd LC_BUILD_VERSION/{in_bv=1; next} in_bv && $1=="minos"{print $2; exit}')
  if [ -z "$app_minos" ]; then app_minos="missing"; fi
  if [ -z "$helper_minos" ]; then helper_minos="missing"; fi

  if [ -n "$expect_vcs_rev" ]; then
    ruby -e '
      actual, expected = ARGV
      if actual == "unavailable" || !actual.downcase.start_with?(expected.downcase)
        warn "Gate 4 failed: bundled k9k-core vcs.revision=#{actual.inspect} does not match --expect-vcs-rev #{expected.inspect}"
        exit 1
      end
    ' "$vcs_rev" "$expect_vcs_rev"
  fi

  if [ "$require_clean_vcs" = "true" ]; then
    if [ "$vcs_modified" = "true" ]; then
      echo "Gate 4 failed: bundled k9k-core reports vcs.modified=true (--require-clean-vcs)" >&2
      exit 1
    fi
    if [ "$helper_minos" != "$bundle_min_macos" ]; then
      echo "Gate 4 failed: bundled k9k-core minos '$helper_minos' != LSMinimumSystemVersion '$bundle_min_macos'" >&2
      exit 1
    fi
    if [ "$app_minos" != "$bundle_min_macos" ]; then
      echo "Gate 4 failed: K9k.app binary minos '$app_minos' != LSMinimumSystemVersion '$bundle_min_macos'" >&2
      exit 1
    fi
    if strings - "$app_bin" | grep -Fq "$root"; then
      echo "Gate 4 failed: workspace root path leaked into $app_bin" >&2
      exit 1
    fi
    if strings - "$app_bin" | grep -Fq '/Users/'; then
      echo "Gate 4 failed: host /Users/ path leaked into $app_bin" >&2
      exit 1
    fi
  fi

  app_bin_sha256=$(shasum -a 256 "$app_bin" | awk '{print $1}')
  helper_sha256=$(shasum -a 256 "$bundled_helper" | awk '{print $1}')
  gate4_status="PASSED"
}

# =============================================================================
# Gate 5: Strict Ad-Hoc Signature
# =============================================================================
gate_5_codesign_verify() {
  codesign --verify --strict "$bundled_helper"
  codesign --verify --deep --strict "$app_bundle"

  helper_sig_info=$(codesign -dvvv "$bundled_helper" 2>&1)
  app_sig_info=$(codesign -dvvv "$app_bundle" 2>&1)

  if ! printf '%s\n' "$helper_sig_info" | grep -Fq "Signature=adhoc"; then
    echo "Gate 5 failed: expected Signature=adhoc on bundled helper" >&2
    exit 1
  fi
  if ! printf '%s\n' "$app_sig_info" | grep -Fq "Signature=adhoc"; then
    echo "Gate 5 failed: expected Signature=adhoc on K9k.app" >&2
    exit 1
  fi

  app_team_id=$(printf '%s\n' "$app_sig_info" | awk -F= '/^TeamIdentifier=/{print $2; exit}')
  app_cdhash=$(printf '%s\n' "$app_sig_info" | awk -F= '/^CDHash=/{print $2; exit}')
  helper_cdhash=$(printf '%s\n' "$helper_sig_info" | awk -F= '/^CDHash=/{print $2; exit}')
  if [ -z "$app_team_id" ]; then app_team_id="not set"; fi
  if [ -z "$app_cdhash" ]; then app_cdhash="unknown"; fi
  if [ -z "$helper_cdhash" ]; then helper_cdhash="unknown"; fi

  gate5_status="PASSED (adhoc only; TeamIdentifier=${app_team_id}; not Developer ID / not notarized)"
}

# =============================================================================
# Gate 6: Direct NDJSON Bundled-Helper Isolation & Read-Only Guard Suite
# =============================================================================
gate_6_helper_isolation_and_readonly() {
  g6_dir="$scratch/g6"
  g6_home="$g6_dir/home"
  mkdir -p "$g6_home/.kube" "$g6_home/.config"

  cat > "$g6_home/.kube/config" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-personal-prod
clusters:
  - name: decoy-cluster
    cluster:
      server: https://decoy.invalid.example:6443
users:
  - name: decoy-user
    user:
      token: K9K_CANARY_DECOY_TOKEN_7741
contexts:
  - name: decoy-personal-prod
    context:
      cluster: decoy-cluster
      user: decoy-user
EOF
  ln -s "$g6_home/.kube/config" "$g6_dir/aliased-decoy.yaml"

  cat > "$g6_dir/empty.yaml" <<'EOF'
apiVersion: v1
kind: Config
contexts: []
EOF

  cat > "$g6_dir/invalid.yaml" <<'EOF'
apiVersion: v1
clusters:
  - [unterminated
EOF

  cat > "$g6_dir/external-prod.yaml" <<'EOF'
apiVersion: v1
kind: Config
current-context: external-prod
clusters:
  - name: external-prod
    cluster:
      server: https://api.prod.example.com:6443
users:
  - name: prod-user
    user:
      token: K9K_CANARY_EXT_TOKEN_8852
contexts:
  - name: external-prod
    context:
      cluster: external-prod
      user: prod-user
EOF

  cat > "$g6_dir/exec-auth.yaml" <<'EOF'
apiVersion: v1
kind: Config
current-context: exec-blocked
clusters:
  - name: local-exec
    cluster:
      server: https://127.0.0.1:6443
      insecure-skip-tls-verify: true
users:
  - name: exec-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: /usr/bin/false
        args:
          - K9K_CANARY_EXEC_ARG_9963
        interactiveMode: Never
contexts:
  - name: exec-blocked
    context:
      cluster: local-exec
      user: exec-user
EOF

  cat > "$g6_dir/proxy-url.yaml" <<'EOF'
apiVersion: v1
kind: Config
current-context: proxy-blocked
clusters:
  - name: local-proxy
    cluster:
      server: https://127.0.0.1:6443
      insecure-skip-tls-verify: true
      proxy-url: http://proxy.canary.example:3128
users:
  - name: proxy-user
    user:
      token: K9K_CANARY_PROXY_TOKEN_1174
contexts:
  - name: proxy-blocked
    context:
      cluster: local-proxy
      user: proxy-user
EOF

  chmod 600 \
    "$g6_home/.kube/config" \
    "$g6_dir/empty.yaml" \
    "$g6_dir/invalid.yaml" \
    "$g6_dir/external-prod.yaml" \
    "$g6_dir/exec-auth.yaml" \
    "$g6_dir/proxy-url.yaml"

  ruby -rjson -ropen3 -e '
    helper, g6_dir, g6_home = ARGV
    decoy_kc = File.join(g6_home, ".kube", "config")
    symlink_kc = File.join(g6_dir, "aliased-decoy.yaml")
    empty_kc = File.join(g6_dir, "empty.yaml")
    invalid_kc = File.join(g6_dir, "invalid.yaml")
    external_kc = File.join(g6_dir, "external-prod.yaml")
    exec_kc = File.join(g6_dir, "exec-auth.yaml")
    proxy_kc = File.join(g6_dir, "proxy-url.yaml")

    canaries = [
      "K9K_CANARY_DECOY_TOKEN_7741",
      "decoy.invalid.example",
      "decoy-personal-prod",
      "K9K_CANARY_EXT_TOKEN_8852",
      "api.prod.example.com",
      "K9K_CANARY_EXEC_ARG_9963",
      "proxy.canary.example",
      "K9K_CANARY_PROXY_TOKEN_1174",
    ]
    redact = lambda do |text|
      out = text.to_s.dup
      canaries.each { |c| out.gsub!(c, "[REDACTED_CANARY]") }
      out
    end
    fail_g6 = lambda do |msg|
      warn "Gate 6 failed: #{redact.call(msg)}"
      exit 1
    end

    env = {
      "HOME" => g6_home,
      "XDG_CONFIG_HOME" => File.join(g6_home, ".config"),
      "KUBECONFIG" => "",
      "K9K_DISPOSABLE_ONLY" => "1",
      "K9S_CONFIG_DIR" => nil,
      "HTTP_PROXY" => nil,
      "HTTPS_PROXY" => nil,
      "ALL_PROXY" => nil,
      "http_proxy" => nil,
      "https_proxy" => nil,
      "all_proxy" => nil,
      "KUBERNETES_MASTER" => nil,
      "KUBERNETES_SERVICE_HOST" => nil,
      "KUBERNETES_SERVICE_PORT" => nil,
    }
    ENV.keys.each { |k| env[k] = nil if k.match?(/\AKUBECTL_/i) }

    Open3.popen3(env, helper, "serve") do |stdin, stdout, stderr, thr|
      stdin.sync = true
      stderr_leak = nil
      stderr_thread = Thread.new do
        begin
          collected = String.new(encoding: Encoding::BINARY)
          while (chunk = stderr.read(4096))
            collected << chunk if collected.bytesize < 65_536
          end
          utf8 = collected.force_encoding(Encoding::UTF_8).scrub
          leaked = canaries.find { |c| utf8.include?(c) }
          stderr_leak = leaked if leaked
        rescue IOError
          nil
        end
      end

      buf = String.new(encoding: Encoding::BINARY)
      read_line = lambda do |op|
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10.0
        loop do
          if (idx = buf.index("\n"))
            return buf.slice!(0, idx + 1).force_encoding(Encoding::UTF_8)
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          fail_g6.call("timed out waiting for #{op}") if remaining <= 0
          ready = IO.select([stdout], nil, nil, remaining)
          fail_g6.call("timed out waiting for #{op}") unless ready
          begin
            buf << stdout.read_nonblock(65_536)
          rescue IO::WaitReadable
            next
          rescue EOFError
            fail_g6.call("unexpected EOF waiting for #{op}")
          end
        end
      end

      call_rpc = lambda do |id, op, params = {}|
        stdin.puts(JSON.generate({ version: 1, id: id, operation: op, params: params }))
        line = read_line.call(op)
        if canaries.any? { |c| line.include?(c) }
          fail_g6.call("canary secret/endpoint leaked in response to #{op}: #{line}")
        end
        parsed = JSON.parse(line)
        fail_g6.call("mismatched response id for #{op}: expected #{id}, got #{parsed["id"].inspect}") unless parsed["id"] == id
        parsed
      end

      has_diag = lambda do |resp, code|
        diags = resp.dig("result", "diagnostics")
        diags.is_a?(Array) && diags.any? { |d| d.is_a?(Hash) && d["code"] == code }
      end

      begin
        # 1. Health check
        r = call_rpc.call("q01", "health.ping")
        fail_g6.call("health.ping failed: #{r}") unless r["error"].nil? && r.dig("result", "status") == "ok"

        # 2. Initial disposable status (missing, source=disposable, paths=[])
        r = call_rpc.call("q02", "kubeconfig.status")
        unless r["error"].nil? &&
               r.dig("result", "state") == "missing" &&
               r.dig("result", "source") == "disposable" &&
               r.dig("result", "paths") == [] &&
               has_diag.call(r, "disposable_kubeconfig_required")
          fail_g6.call("bad initial disposable kubeconfig.status: #{r}")
        end

        # 3. Decoy ~/.kube/config must not appear in context.list
        r = call_rpc.call("q03", "context.list")
        fail_g6.call("expected empty context.list, got #{r}") unless r["error"].nil? && r["result"] == []

        # 4-6. Reject ~/.kube/config, symlink to ~/.kube/config, and useDefault: true
        r = call_rpc.call("q04", "kubeconfig.reload", { "path" => decoy_kc })
        fail_g6.call("disposable mode allowed loading ~/.kube/config: #{r}") if r["error"].nil?

        r = call_rpc.call("q05", "kubeconfig.reload", { "path" => symlink_kc })
        fail_g6.call("disposable mode allowed loading symlink into ~/.kube: #{r}") if r["error"].nil?

        r = call_rpc.call("q06", "kubeconfig.reload", { "useDefault" => true })
        fail_g6.call("disposable mode allowed useDefault=true: #{r}") if r["error"].nil?

        # 7. empty.yaml -> state=empty
        r = call_rpc.call("q07", "kubeconfig.reload", { "path" => empty_kc })
        unless r["error"].nil? && r.dig("result", "state") == "empty" && r.dig("result", "contextCount") == 0
          fail_g6.call("expected empty state for empty.yaml, got #{r}")
        end

        # 8. invalid.yaml -> state=invalid
        r = call_rpc.call("q08", "kubeconfig.reload", { "path" => invalid_kc })
        unless r["error"].nil? && r.dig("result", "state") == "invalid"
          fail_g6.call("expected invalid state for invalid.yaml, got #{r}")
        end

        # 9-11. external-prod.yaml -> invalid_current_context + disposable_policy_blocked + context.inspect + context.select refused
        r = call_rpc.call("q09", "kubeconfig.reload", { "path" => external_kc })
        unless r["error"].nil? &&
               r.dig("result", "state") == "invalid_current_context" &&
               r.dig("result", "activeContext").to_s.empty? &&
               has_diag.call(r, "disposable_policy_blocked")
          fail_g6.call("expected disposable_policy_blocked for external-prod.yaml, got #{r}")
        end
        r = call_rpc.call("q10", "context.inspect", { "name" => "external-prod" })
        fail_g6.call("context.inspect missing disposable_policy_blocked: #{r}") unless r["error"].nil? && has_diag.call(r, "disposable_policy_blocked")
        r = call_rpc.call("q11", "context.select", { "name" => "external-prod" })
        fail_g6.call("context.select unexpectedly accepted external-prod: #{r}") if r["error"].nil?

        # 12-13. exec-auth.yaml -> invalid_current_context + disposable_policy_blocked + context.select refused
        r = call_rpc.call("q12", "kubeconfig.reload", { "path" => exec_kc })
        unless r["error"].nil? &&
               r.dig("result", "state") == "invalid_current_context" &&
               r.dig("result", "activeContext").to_s.empty? &&
               has_diag.call(r, "disposable_policy_blocked")
          fail_g6.call("expected disposable_policy_blocked for exec-auth.yaml, got #{r}")
        end
        r = call_rpc.call("q13", "context.select", { "name" => "exec-blocked" })
        fail_g6.call("context.select unexpectedly accepted exec-blocked: #{r}") if r["error"].nil?

        # 14-15. proxy-url.yaml -> invalid_current_context + disposable_policy_blocked + context.select refused
        r = call_rpc.call("q14", "kubeconfig.reload", { "path" => proxy_kc })
        unless r["error"].nil? &&
               r.dig("result", "state") == "invalid_current_context" &&
               r.dig("result", "activeContext").to_s.empty? &&
               has_diag.call(r, "disposable_policy_blocked")
          fail_g6.call("expected disposable_policy_blocked for proxy-url.yaml, got #{r}")
        end
        r = call_rpc.call("q15", "context.select", { "name" => "proxy-blocked" })
        fail_g6.call("context.select unexpectedly accepted proxy-blocked: #{r}") if r["error"].nil?

        # 16-19. policy.readOnly blocks resource.delete, context.update, and deployment.rollback with code == "read_only"
        r = call_rpc.call("q16", "policy.readOnly", { "enabled" => true })
        fail_g6.call("policy.readOnly failed: #{r}") unless r["error"].nil? && r.dig("result", "enabled") == true

        r = call_rpc.call("q17", "resource.delete", {
          "gvr" => "v1/pods",
          "namespace" => "team-a",
          "name" => "k9k-nonexistent-readonly-guard",
          "confirm" => true,
        })
        fail_g6.call("resource.delete not blocked with read_only: #{r}") unless r.dig("error", "code") == "read_only"

        r = call_rpc.call("q18", "context.update", {
          "name" => "proxy-blocked",
          "namespace" => "team-a",
          "confirm" => true,
        })
        fail_g6.call("context.update not blocked with read_only: #{r}") unless r.dig("error", "code") == "read_only"

        r = call_rpc.call("q19", "deployment.rollback", {
          "namespace" => "team-a",
          "replicaSet" => "k9k-nonexistent-readonly-guard",
          "expectedRSUID" => "uid-0",
          "confirm" => true,
        })
        fail_g6.call("deployment.rollback not blocked with read_only: #{r}") unless r.dig("error", "code") == "read_only"

        stdin.close
        fail_g6.call("bundled k9k-core helper did not exit cleanly after EOF") unless thr.join(5) && thr.value && thr.value.success?
      ensure
        stdin.close unless stdin.closed?
        unless thr.join(2)
          begin
            Process.kill("TERM", thr.pid)
          rescue Errno::ESRCH
            nil
          end
          unless thr.join(1)
            begin
              Process.kill("KILL", thr.pid)
            rescue Errno::ESRCH
              nil
            end
            thr.join(1)
          end
        end
        stdout.close unless stdout.closed?
        stderr.close unless stderr.closed?
        stderr_thread.join(1)
      end

      fail_g6.call("canary leaked onto helper stderr") if stderr_leak
    end
  ' "$bundled_helper" "$g6_dir" "$g6_home"

  gate6_status="PASSED (19 NDJSON assertions, 0 canary leaks)"
}

# =============================================================================
# Gate 7: Full Swift ClusterStore + Headless SwiftUI Qualification
# =============================================================================
gate_7_swift_harnesses() {
  if [ "$skip_swift_harnesses" = "true" ]; then
    gate7_status="SKIPPED (--skip-swift-harnesses)"
    return 0
  fi
  K9K_CORE_PATH="$bundled_helper" K9K_GO_JOBS="${K9K_GO_JOBS:-1}" "$root/Scripts/test-onboarding-recovery.sh"
  K9K_CORE_PATH="$bundled_helper" K9K_GO_JOBS="${K9K_GO_JOBS:-1}" "$root/Scripts/test-macos-ui-harness.sh"
  gate7_status="PASSED"
}

# Execute all 7 qualification gates directly under set -e (never inside `if !`).
gate_1_sha256
gate_2_unpack_and_symlink_audit
gate_3_info_plist
gate_4_macho_otool_and_buildinfo
gate_5_codesign_verify
gate_6_helper_isolation_and_readonly
gate_7_swift_harnesses

cat <<EOF
K9k Preview Archive Qualification Summary
=========================================
archive_name:        $zip_base
archive_sha256:      $archive_sha256
expected_arch:       $expected_arch (goarch=$expected_goarch)
bundle_id:           $bundle_id
bundle_short_ver:    $bundle_short_ver
bundle_version:      $bundle_ver
min_macos_plist:     $bundle_min_macos
app_bin_minos:       $app_minos
helper_minos:        $helper_minos
app_bin_sha256:      $app_bin_sha256
helper_sha256:       $helper_sha256
helper_vcs_revision: $vcs_rev
helper_vcs_modified: $vcs_modified
signing_status:      adhoc (TeamIdentifier=$app_team_id; locally ad-hoc signed ONLY; NOT Developer ID signed; NOT notarized)
app_cdhash:          $app_cdhash
helper_cdhash:       $helper_cdhash
gate_1_sha256:       $gate1_status
gate_2_unpack:       $gate2_status
gate_3_info_plist:   $gate3_status
gate_4_macho_go:     $gate4_status
gate_5_codesign:     $gate5_status
gate_6_ndjson_iso:   $gate6_status
gate_7_swift_ui:     $gate7_status
qualification:       PASSED
EOF
