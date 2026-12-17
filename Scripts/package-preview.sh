#!/bin/sh
# Builds and verifies a locally ad-hoc signed K9k.app preview bundle and zip
# archive inside a fresh unique local artifact directory (default under .local/).
#
# IMPORTANT: Developer ID / distribution signing identities are absent on local
# builds. This script produces a locally ad-hoc signed preview (`codesign --sign -`)
# ONLY — NEVER a Developer ID or notarized distribution artifact.
#
# Usage:
#   Scripts/package-preview.sh [--dry-run] [--allow-dirty] [--configuration Debug|Release] [outdir]
#   Scripts/package-preview.sh --verify-archive <path-to-preview.zip>
set -eu

dry_run=false
allow_dirty=false
configuration="Debug"
verify_archive=""
outdir=""
saw_outdir=false

verify_scratch=""
unpack_dir=""
cleanup_preview_tmp() {
  if [ -n "$verify_scratch" ]; then
    rm -rf "$verify_scratch"
  fi
  if [ -n "$unpack_dir" ]; then
    rm -rf "$unpack_dir"
  fi
}
trap cleanup_preview_tmp EXIT HUP INT TERM

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      dry_run=true
      shift
      ;;
    --allow-dirty)
      allow_dirty=true
      shift
      ;;
    --configuration)
      shift
      if [ "$#" -eq 0 ]; then
        echo "--configuration requires Debug or Release" >&2
        exit 1
      fi
      configuration="$1"
      shift
      ;;
    --configuration=*)
      configuration="${1#*=}"
      shift
      ;;
    --verify-archive)
      shift
      if [ "$#" -eq 0 ]; then
        echo "--verify-archive requires a zip archive path" >&2
        exit 1
      fi
      verify_archive="$1"
      shift
      ;;
    --verify-archive=*)
      verify_archive="${1#*=}"
      shift
      ;;
    -*)
      echo "Unknown option: $1 (usage: package-preview.sh [--dry-run] [--allow-dirty] [--configuration Debug|Release] [outdir] | --verify-archive <zip>)" >&2
      exit 1
      ;;
    *)
      if [ "$saw_outdir" = "true" ]; then
        echo "Unexpected positional argument: $1" >&2
        exit 1
      fi
      saw_outdir=true
      outdir="$1"
      shift
      ;;
  esac
done

case "$configuration" in
  Debug|Release) ;;
  *)
    echo "Unsupported configuration '$configuration': must be Debug or Release." >&2
    exit 1
    ;;
esac

if ! command -v ruby >/dev/null 2>&1; then
  echo "ruby is required for preview path safety and offline bundle verification." >&2
  exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
arch_tag=$(uname -m)
case "$arch_tag" in
  arm64) go_arch="arm64" ;;
  x86_64) go_arch="amd64" ;;
  *)
    echo "Unsupported host architecture: $arch_tag" >&2
    exit 1
    ;;
esac

# Validate destination directory safely before any write or build (even in --dry-run):
# rejects symlinks, system/HOME/repo dirs, and refuses to overwrite any existing
# directory containing unrelated files.
validate_outdir() {
  ruby -e '
    root, outdir = ARGV
    def fail_dir(msg)
      warn "package-preview: #{msg}"
      exit 1
    end

    fail_dir("Output directory must not be empty.") if outdir.nil? || outdir.strip.empty?
    fail_dir("Output directory must be a single path.") if outdir.include?(":")
    fail_dir("Output directory contains invalid characters.") if outdir.match?(/[\0\r\n]/)

    def strip_os_root_symlink(path)
      [%w[/tmp private/tmp /private/tmp], %w[/var private/var /private/var]].each do |link, target, repl|
        next unless File.symlink?(link) && File.readlink(link) == target
        return repl if path == link
        return "#{repl}#{path[link.length..]}" if path.start_with?("#{link}/")
      end
      path
    end

    uncollapsed = outdir.start_with?("/") ? strip_os_root_symlink(outdir) : File.join(strip_os_root_symlink(Dir.pwd), outdir)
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
        fail_dir("Refusing symlink path component in output directory: #{cur}") if stat.symlink?
      rescue Errno::ENOENT
        next
      end
    end

    def canonical(path)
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

    real_root = canonical(root)
    real_local = File.join(real_root, ".local")
    real_out = canonical(outdir)

    forbidden = %w[/ /tmp /private/tmp /var /private/var /Users /Applications]
    fail_dir("Refusing unsafe output directory: #{real_out}") if forbidden.include?(real_out) || real_out == real_root || real_out == real_local
    if within?(real_out, real_root) && !within?(real_out, real_local)
      fail_dir("Output directory inside repository must live under .local/ (got #{real_out}).")
    end

    homes = [ENV["HOME"], Dir.home].compact.reject(&:empty?).uniq
    homes.each do |h|
      real_h = canonical(h)
      fail_dir("Refusing to write preview directly into HOME (#{real_h}).") if real_out == real_h
      real_kube = canonical(File.join(h, ".kube"))
      fail_dir("Refusing output directory inside ~/.kube (#{real_out}).") if within?(real_out, real_kube)
    end

    if File.exist?(outdir) || File.symlink?(outdir)
      stat = File.lstat(outdir)
      fail_dir("Refusing symlink output directory: #{outdir}") if stat.symlink?
      fail_dir("Output path exists and is not a directory: #{outdir}") unless stat.directory?

      entries = Dir.children(outdir)
      unless entries.empty?
        marker = File.join(outdir, ".k9k-preview-dir")
        unless File.file?(marker) && !File.symlink?(marker)
          fail_dir("Refusing to overwrite unrelated non-empty directory #{outdir} (missing .k9k-preview-dir marker). Choose a fresh unique directory.")
        end
        allowed_re = /\A(?:\.k9k-preview-dir|K9k\.app|PREVIEW_MANIFEST\.txt|K9k-preview-macos-[a-z0-9_]+\.zip(?:\.sha256)?)\z/
        entries.each do |entry|
          full = File.join(outdir, entry)
          fail_dir("Refusing symlink inside preview directory: #{full}") if File.symlink?(full)
          unless entry.match?(allowed_re)
            fail_dir("Refusing to overwrite directory #{outdir} containing unrelated entry #{entry.inspect}. Choose a fresh unique directory.")
          end
        end
      end
    end
  ' "$root" "$1"
}

verify_linked_libs() {
  bin_path="$1"
  otool_out=$(otool -L "$bin_path") || exit 1
  ruby -e '
    bin, out = ARGV
    lines = out.lines.drop(1)
    abort("otool -L returned no linked libraries for #{bin}") if lines.empty?
    lines.each do |raw|
      lib = raw.strip.sub(/\s+\(compatibility version.*\z/, "")
      next if lib.empty?
      allowed = lib.start_with?("/System/Library/", "/usr/lib/", "@rpath/", "@executable_path/")
      unless allowed
        warn "Disallowed dynamic library reference in #{bin}: #{lib}"
        exit 1
      end
    end
  ' "$bin_path" "$otool_out" || exit 1
}

verify_app_bundle() {
  target_app="$1"
  expected_arch="$2"

  app_bin="$target_app/Contents/MacOS/K9k"
  bundled_helper="$target_app/Contents/Resources/k9k-core"
  info_plist="$target_app/Contents/Info.plist"

  for req_exec in "$app_bin" "$bundled_helper"; do
    if [ -L "$req_exec" ] || [ ! -x "$req_exec" ]; then
      echo "Missing or invalid executable in bundle: $req_exec" >&2
      exit 1
    fi
    if ! file -b "$req_exec" | grep -Eq "Mach-O.*${expected_arch}"; then
      echo "Mach-O architecture mismatch on $req_exec: expected Mach-O $expected_arch, got $(file -b "$req_exec")" >&2
      exit 1
    fi
    verify_linked_libs "$req_exec"
  done

  if [ -L "$info_plist" ] || [ ! -f "$info_plist" ]; then
    echo "Missing Info.plist at $info_plist" >&2
    exit 1
  fi
  plutil -lint "$info_plist" >/dev/null || exit 1
  bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info_plist") || exit 1
  bundle_exec=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$info_plist") || exit 1
  bundle_pkg_type=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$info_plist") || exit 1
  bundle_short_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist") || exit 1
  bundle_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$info_plist") || exit 1
  bundle_min_macos=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$info_plist") || exit 1
  if [ "$bundle_id" != "com.k9k.app" ]; then
    echo "Unexpected Info.plist CFBundleIdentifier: got '$bundle_id', expected 'com.k9k.app'" >&2
    exit 1
  fi
  if [ "$bundle_exec" != "K9k" ]; then
    echo "Unexpected Info.plist CFBundleExecutable: got '$bundle_exec', expected 'K9k'" >&2
    exit 1
  fi
  if [ "$bundle_pkg_type" != "APPL" ]; then
    echo "Unexpected Info.plist CFBundlePackageType: got '$bundle_pkg_type', expected 'APPL'" >&2
    exit 1
  fi
  if [ -z "$bundle_short_ver" ] || [ -z "$bundle_ver" ] || [ -z "$bundle_min_macos" ]; then
    echo "Info.plist missing required non-empty version or LSMinimumSystemVersion metadata." >&2
    exit 1
  fi

  codesign --verify --strict "$bundled_helper" || exit 1
  helper_sig_info=$(codesign -dvv "$bundled_helper" 2>&1) || exit 1
  if ! printf '%s\n' "$helper_sig_info" | grep -Fq "Signature=adhoc"; then
    echo "Expected locally ad-hoc signature (Signature=adhoc) on bundled helper." >&2
    exit 1
  fi

  codesign --verify --deep --strict "$target_app" || exit 1
  sig_info=$(codesign -dvv "$target_app" 2>&1) || exit 1
  if ! printf '%s\n' "$sig_info" | grep -Fq "Signature=adhoc"; then
    echo "Expected locally ad-hoc signature (Signature=adhoc) on preview bundle." >&2
    exit 1
  fi

  # Offline sequential helper check under K9K_DISPOSABLE_ONLY=1 with isolated
  # temp HOME containing a decoy ~/.kube/config AND an invented external-cluster
  # kubeconfig to confirm zero ~/.kube fallback and zero external connectivity.
  umask 077
  verify_scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-helper-verify.XXXXXX")
  mkdir -p "$verify_scratch/home/.kube" "$verify_scratch/home/.config"
  cat > "$verify_scratch/home/.kube/config" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-do-not-read
clusters:
  - name: decoy-cluster
    cluster:
      server: https://127.0.0.1:1
users:
  - name: decoy-user
    user:
      token: decoy-preview-secret
contexts:
  - name: decoy-do-not-read
    context:
      cluster: decoy-cluster
      user: decoy-user
EOF
  cat > "$verify_scratch/external-prod.yaml" <<'EOF'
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
      token: synthetic-external-token
contexts:
  - name: external-prod
    context:
      cluster: external-prod
      user: prod-user
EOF
  chmod 600 "$verify_scratch/home/.kube/config" "$verify_scratch/external-prod.yaml"

  ruby -rjson -ropen3 -e '
    helper, home, external_kc = ARGV
    decoy_kc = File.join(home, ".kube", "config")
    env = {
      "HOME" => home,
      "XDG_CONFIG_HOME" => File.join(home, ".config"),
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
      stderr_thread = Thread.new do
        begin
          while stderr.read(4096)
          end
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
          raise "Timed out waiting for #{op}" if remaining <= 0
          ready = IO.select([stdout], nil, nil, remaining)
          raise "Timed out waiting for #{op}" unless ready
          begin
            buf << stdout.read_nonblock(65_536)
          rescue IO::WaitReadable
            next
          rescue EOFError
            raise "EOF waiting for #{op}"
          end
        end
      end
      call_rpc = lambda do |id, op, params = {}|
        stdin.puts(JSON.generate({ version: 1, id: id, operation: op, params: params }))
        line = read_line.call(op)
        env_json = JSON.parse(line)
        raise "mismatched id #{env_json["id"]}" unless env_json["id"] == id
        env_json
      end

      begin
        ping = call_rpc.call("v1", "health.ping")
        raise "bad ping #{ping}" unless ping["error"].nil? && ping.dig("result", "status") == "ok"

        st = call_rpc.call("v2", "kubeconfig.status")
        raise "bad disposable status #{st}" unless st["error"].nil? && st.dig("result", "state") == "missing" && st.dig("result", "source") == "disposable"

        ctxs = call_rpc.call("v3", "context.list")
        raise "decoy leaked into context.list: #{ctxs}" unless ctxs["error"].nil? && ctxs["result"] == []

        decoy_reload = call_rpc.call("v4", "kubeconfig.reload", { "path" => decoy_kc })
        raise "disposable mode allowed loading ~/.kube/config: #{decoy_reload}" if decoy_reload["error"].nil?

        ext_reload = call_rpc.call("v5", "kubeconfig.reload", { "path" => external_kc })
        raise "disposable mode connected to external cluster: #{ext_reload}" unless ext_reload["error"].nil? && ext_reload.dig("result", "state") == "invalid_current_context" && ext_reload.dig("result", "activeContext").to_s.empty?

        ext_sel = call_rpc.call("v6", "context.select", { "name" => "external-prod" })
        raise "disposable mode selected external cluster context: #{ext_sel}" if ext_sel["error"].nil?

        stdin.close
        raise "helper did not exit cleanly" unless thr.join(5) && thr.value && thr.value.success?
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
    end
  ' "$bundled_helper" "$verify_scratch/home" "$verify_scratch/external-prod.yaml" || exit 1

  rm -rf "$verify_scratch"
  verify_scratch=""
}

verify_zip_archive() {
  zip_file="$1"
  if [ -L "$zip_file" ] || [ ! -f "$zip_file" ]; then
    echo "Archive not found or is a symlink: $zip_file" >&2
    exit 1
  fi
  if [ -L "$zip_file.sha256" ]; then
    echo "Refusing symlinked checksum file: $zip_file.sha256" >&2
    exit 1
  fi
  if [ -e "$zip_file.sha256" ]; then
    if [ ! -f "$zip_file.sha256" ]; then
      echo "Checksum path is not a regular file: $zip_file.sha256" >&2
      exit 1
    fi
    zip_base=$(basename -- "$zip_file")
    ruby -e '
      sha_path, expected_name = ARGV
      lines = File.readlines(sha_path, chomp: true).reject(&:empty?)
      if lines.length != 1
        warn "Expected exactly one checksum entry in #{sha_path}, got #{lines.length}"
        exit 1
      end
      m = /\A([0-9a-fA-F]{64}) [ *](.+)\z/.match(lines.first)
      unless m
        warn "Malformed SHA-256 checksum line in #{sha_path}"
        exit 1
      end
      recorded = m[2]
      if recorded != expected_name
        warn "Checksum filename mismatch in #{sha_path}: recorded #{recorded.inspect}, expected #{expected_name.inspect}"
        exit 1
      end
    ' "$zip_file.sha256" "$zip_base" || exit 1
    zip_dir=$(CDPATH= cd -- "$(dirname -- "$zip_file")" && pwd)
    (cd "$zip_dir" && shasum -a 256 -c "${zip_base}.sha256" >/dev/null) || exit 1
  fi
  umask 077
  unpack_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-unpack.XXXXXX")
  ditto -x -k "$zip_file" "$unpack_dir" || exit 1
  if [ ! -d "$unpack_dir/K9k.app" ]; then
    echo "Unpacked archive did not contain K9k.app" >&2
    exit 1
  fi
  verify_app_bundle "$unpack_dir/K9k.app" "$arch_tag"
  rm -rf "$unpack_dir"
  unpack_dir=""
}

if [ -n "$verify_archive" ]; then
  verify_zip_archive "$verify_archive"
  echo "Verified preview archive (checksum, clean unpack, Mach-O architecture, Info.plist, strict ad-hoc signature, and disposable-only helper isolation): $verify_archive"
  exit 0
fi

if [ "$saw_outdir" = "false" ]; then
  stamp=$(date -u +%Y%m%d-%H%M%S)
  outdir="$root/.local/preview-${stamp}-$$"
fi
validate_outdir "$outdir"

go_jobs="${K9K_GO_JOBS:-1}"
xcode_jobs="${K9K_XCODE_JOBS:-1}"
derived="$root/DerivedData"

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would build & verify locally ad-hoc signed K9k preview:"
  echo "  configuration: $configuration"
  echo "  allow dirty:   $allow_dirty"
  echo "  architecture:  $arch_tag (Go GOARCH=$go_arch)"
  echo "  build jobs:    go=$go_jobs, xcode=$xcode_jobs"
  echo "  signing:       ad-hoc local signature only ('-'; no Developer ID / not notarized)"
  echo "  output dir:    $outdir (validated; refuses overwriting unrelated folders)"
  echo "  artifacts:     $outdir/K9k.app, $outdir/K9k-preview-macos-${arch_tag}.zip, .sha256, PREVIEW_MANIFEST.txt"
  exit 0
fi

git_commit=$(git -C "$root" rev-parse HEAD 2>/dev/null || printf 'unknown')
git_branch=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown')
git_porcelain=$(git -C "$root" status --porcelain 2>/dev/null || true)
if [ -z "$git_porcelain" ]; then
  worktree_status="clean"
elif [ "$allow_dirty" = "true" ]; then
  worktree_status="dirty (--allow-dirty)"
else
  worktree_status="dirty"
fi
if [ "$configuration" = "Release" ] && [ "$allow_dirty" = "false" ]; then
  if ! git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Release preview builds require a git worktree for provenance (or pass --allow-dirty)." >&2
    exit 1
  fi
  if [ -n "$git_porcelain" ]; then
    echo "Refusing Release preview build from a dirty git worktree. Commit/stash changes or pass --allow-dirty." >&2
    exit 1
  fi
fi

if ! xcrun metal --version >/dev/null 2>&1; then
  xcode_ver=$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')
  echo "Metal Toolchain is not installed for the active Xcode (${xcode_ver:-unknown}), which SwiftTerm requires for Shaders.metal." >&2
  echo "Install it first with: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

# 1. Build bundled k9k-core helper matching host architecture with bounded jobs.
GOOS=darwin GOARCH="$go_arch" K9K_GO_JOBS="$go_jobs" "$root/Scripts/build-core.sh"
helper="$root/Backend/bin/k9k-core"
if [ ! -x "$helper" ]; then
  echo "Expected built helper at $helper." >&2
  exit 1
fi

helper_vcs_lines=$(go version -m "$helper" 2>/dev/null | awk '$1=="build" && ($2 ~ /^vcs\.revision=/ || $2 ~ /^vcs\.modified=/) { print "  " $2 }' || true)
if [ "$configuration" = "Release" ] && [ "$allow_dirty" = "false" ]; then
  if printf '%s\n' "$helper_vcs_lines" | grep -Fq "vcs.modified=true"; then
    echo "Refusing Release preview: built k9k-core reports vcs.modified=true (pass --allow-dirty to override)." >&2
    exit 1
  fi
fi

# 2. Build K9k.app with bounded Xcode jobs, reusing local DerivedData caches.
if [ "$configuration" = "Release" ]; then
  xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration Release -sdk macosx \
    -jobs "$xcode_jobs" \
    -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
    ARCHS="$arch_tag" ONLY_ACTIVE_ARCH=NO build
else
  xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration Debug -sdk macosx \
    -jobs "$xcode_jobs" \
    -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
    ARCHS="$arch_tag" build
fi

built_app="$derived/Build/Products/$configuration/K9k.app"
if [ ! -d "$built_app" ]; then
  echo "Built app bundle missing at $built_app." >&2
  exit 1
fi

# 3. Assemble clean preview bundle inside validated outdir, embed k9k-core, and seal ad hoc.
mkdir -p "$outdir"
printf 'K9k local ad-hoc preview output directory\n' > "$outdir/.k9k-preview-dir"
preview_app="$outdir/K9k.app"
rm -rf "$preview_app"
ditto "$built_app" "$preview_app"

mkdir -p "$preview_app/Contents/Resources"
cp "$helper" "$preview_app/Contents/Resources/k9k-core"
chmod 755 "$preview_app/Contents/Resources/k9k-core"

if [ "$configuration" = "Release" ]; then
  # Strip N_SO/N_OSO debug-map host paths from the staged Release binary while
  # keeping dSYMs untouched in DerivedData.
  strip -S "$preview_app/Contents/MacOS/K9k" || exit 1
  if strings - "$preview_app/Contents/MacOS/K9k" | grep -Fq "$root"; then
    echo "Host workspace path leaked into staged Release binary: $preview_app/Contents/MacOS/K9k" >&2
    exit 1
  fi

  expected_minos=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$preview_app/Contents/Info.plist") || exit 1
  helper_minos=$(otool -l "$preview_app/Contents/Resources/k9k-core" | awk '/cmd LC_BUILD_VERSION/{in_bv=1; next} in_bv && $1=="minos"{print $2; exit}')
  if [ "$helper_minos" != "$expected_minos" ]; then
    echo "Bundled k9k-core LC_BUILD_VERSION minos mismatch: got '${helper_minos:-missing}', expected '$expected_minos'" >&2
    exit 1
  fi
fi

# Ad-hoc local signature only (signing identities absent; not distribution-signed).
codesign --force --sign - --identifier com.k9k.app.k9k-core "$preview_app/Contents/Resources/k9k-core"
codesign --force --sign - "$preview_app"

# 4. Verify assembled bundle before archiving.
verify_app_bundle "$preview_app" "$arch_tag"

# 5. Archive without AppleDouble sidecars, compute SHA-256, and verify clean unpack.
zip_name="K9k-preview-macos-${arch_tag}.zip"
zip_path="$outdir/$zip_name"
rm -f "$zip_path" "$zip_path.sha256"
ditto -c -k --keepParent --norsrc --noextattr "$preview_app" "$zip_path"
zip_sha=$(shasum -a 256 "$zip_path" | awk '{print $1}')
printf '%s  %s\n' "$zip_sha" "$zip_name" > "$zip_path.sha256"

verify_zip_archive "$zip_path"

info_plist="$preview_app/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info_plist")
marketing_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist")
build_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$info_plist")
min_macos=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$info_plist")
app_arch=$(file -b "$preview_app/Contents/MacOS/K9k")
helper_arch=$(file -b "$preview_app/Contents/Resources/k9k-core")
codesign_info=$(codesign -dvv "$preview_app" 2>&1 | sed 's|^Executable=.*K9k\.app/|Executable=K9k.app/|')
app_cdhash=$(codesign -dvvv "$preview_app" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')
helper_cdhash=$(codesign -dvvv "$preview_app/Contents/Resources/k9k-core" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')

xcode_ver=$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g; s/ *$//')
metal_ver=$(xcrun metal --version 2>&1 | head -n 1 | sed 's/ *$//')
go_ver=$(go version 2>/dev/null | sed 's/ *$//')

file_sha256() {
  if [ -f "$1" ]; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    printf 'absent'
  fi
}

sha_app_bin=$(file_sha256 "$preview_app/Contents/MacOS/K9k")
sha_helper=$(file_sha256 "$preview_app/Contents/Resources/k9k-core")
sha_plist=$(file_sha256 "$preview_app/Contents/Info.plist")
sha_assets=$(file_sha256 "$preview_app/Contents/Resources/Assets.car")
sha_metallib=$(file_sha256 "$preview_app/Contents/Resources/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib")

manifest_app_path="$preview_app"
manifest_zip_path="$zip_path"
case "$manifest_app_path" in
  "$root"/*) manifest_app_path="${manifest_app_path#"$root"/}" ;;
  /Users/*) manifest_app_path="./K9k.app" ;;
esac
case "$manifest_zip_path" in
  "$root"/*) manifest_zip_path="${manifest_zip_path#"$root"/}" ;;
  /Users/*) manifest_zip_path="./$zip_name" ;;
esac
if [ -z "$helper_vcs_lines" ]; then
  helper_vcs_lines="  (unavailable)"
fi

manifest="$outdir/PREVIEW_MANIFEST.txt"
cat > "$manifest" <<EOF
K9k Local Installable Preview Manifest
======================================
Configuration:     $configuration
Bundle Path:       $manifest_app_path
Archive Path:      $manifest_zip_path
Archive SHA-256:   $zip_sha

Git & Go Provenance:
  Git Commit:      $git_commit
  Git Branch:      $git_branch
  Worktree Status: $worktree_status
  k9k-core VCS metadata (go version -m):
$helper_vcs_lines

Toolchain Versions:
  Xcode:           ${xcode_ver:-unknown}
  Metal:           ${metal_ver:-unknown}
  Go:              ${go_ver:-unknown}

Bundle Metadata:
  CFBundleIdentifier:         $bundle_id
  CFBundleShortVersionString: $marketing_ver
  CFBundleVersion:            $build_ver
  LSMinimumSystemVersion:     $min_macos

Verified Executables & Dynamic Link Hygiene (Pre-Archive & Post-Unpack):
  Contents/MacOS/K9k:          $app_arch
  Contents/Resources/k9k-core: $helper_arch
  otool -L hygiene:            PASSED (system /System/Library, /usr/lib, @rpath, or @executable_path only)

Per-File SHA-256 Digests:
  Contents/MacOS/K9k:                                                        $sha_app_bin
  Contents/Resources/k9k-core:                                               $sha_helper
  Contents/Info.plist:                                                       $sha_plist
  Contents/Resources/Assets.car:                                             $sha_assets
  Contents/Resources/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib: $sha_metallib

Code Signing Status (TRUTHFUL DISCLOSURE):
  Locally ad-hoc signed ONLY (codesign --sign -).
  Signing identities are absent; NOT Developer ID signed and NOT notarized.
  Verified pre-archive and post-unpack with:
    codesign --verify --strict Contents/Resources/k9k-core
    codesign --verify --deep --strict K9k.app
  K9k.app CDHash:  ${app_cdhash:-unknown}
  k9k-core CDHash: ${helper_cdhash:-unknown}

codesign -dvv summary:
$codesign_info

Bundled Helper Offline Isolation Check (Post-Unpack):
  PASSED under K9K_DISPOSABLE_ONLY=1:
  - Decoy ~/.kube/config ignored (state=missing, source=disposable, context.list=[])
  - Direct reload of ~/.kube/config rejected
  - External cluster endpoint (https://api.prod.example.com:6443) refused

Safe Disposable Launch Example (Coordinator):
  iso=\$(mktemp -d "\${TMPDIR:-/tmp}/k9k-preview-home.XXXXXX")
  mkdir -p "\$iso/.config"
  env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \\
    -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u K9S_CONFIG_DIR \\
    HOME="\$iso" XDG_CONFIG_HOME="\$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \\
    "$manifest_app_path/Contents/MacOS/K9k" --disposable-only --read-only
  # (If LaunchServices open activation is required, pass explicit --env flags:
  #  open -W -n --env HOME="\$iso" --env XDG_CONFIG_HOME="\$iso/.config" --env KUBECONFIG="" --env K9K_DISPOSABLE_ONLY=1 "$manifest_app_path" --args --disposable-only --read-only)
EOF

echo "Verified locally ad-hoc signed preview ready:"
echo "  App bundle: $preview_app"
echo "  Archive:    $zip_path"
echo "  SHA-256:    $zip_sha"
echo "  Manifest:   $manifest"
