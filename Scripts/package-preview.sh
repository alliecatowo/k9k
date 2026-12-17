#!/bin/sh
# Builds and verifies an easy-to-test locally ad-hoc signed K9k.app preview
# bundle and zip archive under .local/preview/ (gitignored).
#
# IMPORTANT: Signing identities are absent on local builds. This script produces
# an ad-hoc locally signed preview (`codesign --sign -`) ONLY — NEVER a
# Developer ID or notarized distribution artifact.
#
# Usage: Scripts/package-preview.sh [--dry-run] [--configuration Debug|Release] [outdir]
set -eu

dry_run=false
configuration="Debug"
outdir=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      dry_run=true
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
    -*)
      echo "Unknown option: $1 (usage: package-preview.sh [--dry-run] [--configuration Debug|Release] [outdir])" >&2
      exit 1
      ;;
    *)
      if [ -n "$outdir" ]; then
        echo "Unexpected positional argument: $1" >&2
        exit 1
      fi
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

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
outdir="${outdir:-$root/.local/preview}"
go_jobs="${K9K_GO_JOBS:-1}"
xcode_jobs="${K9K_XCODE_JOBS:-1}"
derived="$root/DerivedData"

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would build & verify locally ad-hoc signed K9k preview:"
  echo "  configuration: $configuration"
  echo "  build jobs:    go=$go_jobs, xcode=$xcode_jobs"
  echo "  signing:       ad-hoc local signature only ('-'; no Developer ID / not notarized)"
  echo "  output dir:    $outdir"
  echo "  artifacts:     $outdir/K9k.app, $outdir/K9k-preview-macos-arm64.zip, $outdir/PREVIEW_MANIFEST.txt"
  exit 0
fi

if ! xcrun metal --version >/dev/null 2>&1; then
  xcode_ver=$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')
  echo "Metal Toolchain is not installed for the active Xcode (${xcode_ver:-unknown}), which SwiftTerm requires for Shaders.metal." >&2
  echo "Install it first with: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

# 1. Build bundled k9k-core helper with bounded jobs.
K9K_GO_JOBS="$go_jobs" "$root/Scripts/build-core.sh"
helper="$root/Backend/bin/k9k-core"
if [ ! -x "$helper" ]; then
  echo "Expected built helper at $helper." >&2
  exit 1
fi

# 2. Build K9k.app with bounded Xcode jobs, reusing local DerivedData caches.
xcodebuild -project "$root/K9k.xcodeproj" -scheme K9k -configuration "$configuration" -sdk macosx \
  -jobs "$xcode_jobs" \
  -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build

built_app="$derived/Build/Products/$configuration/K9k.app"
if [ ! -d "$built_app" ]; then
  echo "Built app bundle missing at $built_app." >&2
  exit 1
fi

# 3. Assemble clean preview bundle under outdir, embed k9k-core, and seal ad hoc.
mkdir -p "$outdir"
preview_app="$outdir/K9k.app"
rm -rf "$preview_app"
ditto "$built_app" "$preview_app"

mkdir -p "$preview_app/Contents/Resources"
cp "$helper" "$preview_app/Contents/Resources/k9k-core"
chmod 755 "$preview_app/Contents/Resources/k9k-core"

# Ad-hoc local signature only (signing identities absent; not distribution-signed).
codesign --force --sign - "$preview_app/Contents/Resources/k9k-core"
codesign --force --sign - "$preview_app"

# 4. Verify bundle structure, architectures, Info.plist, and ad-hoc code signature.
app_bin="$preview_app/Contents/MacOS/K9k"
bundled_helper="$preview_app/Contents/Resources/k9k-core"
info_plist="$preview_app/Contents/Info.plist"

if [ ! -x "$app_bin" ]; then
  echo "Missing app executable at $app_bin." >&2
  exit 1
fi
if [ ! -x "$bundled_helper" ]; then
  echo "Missing bundled helper at $bundled_helper." >&2
  exit 1
fi
if [ ! -f "$info_plist" ]; then
  echo "Missing Info.plist at $info_plist." >&2
  exit 1
fi

plutil -lint "$info_plist" >/dev/null
codesign --verify --deep --strict "$preview_app"

bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info_plist")
marketing_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist")
build_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$info_plist")
min_macos=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$info_plist")
app_arch=$(file -b "$app_bin")
helper_arch=$(file -b "$bundled_helper")
codesign_info=$(codesign -dvv "$preview_app" 2>&1)

# 5. Offline sequential verification of bundled helper under K9K_DISPOSABLE_ONLY=1
#    with an isolated temp HOME containing a decoy ~/.kube/config.
umask 077
smoke_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-verify.XXXXXX")
trap 'rm -rf "$smoke_dir"' EXIT HUP INT TERM
mkdir -p "$smoke_dir/home/.kube" "$smoke_dir/home/.config"
cat > "$smoke_dir/home/.kube/config" <<'EOF'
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
chmod 600 "$smoke_dir/home/.kube/config"

ruby -rjson -ropen3 -e '
  helper, home = ARGV
  env = {
    "HOME" => home,
    "XDG_CONFIG_HOME" => File.join(home, ".config"),
    "KUBECONFIG" => "",
    "K9K_DISPOSABLE_ONLY" => "1",
  }
  Open3.popen3(env, helper, "serve") do |stdin, stdout, stderr, thr|
    stdin.sync = true
    req = lambda do |id, op|
      stdin.puts(JSON.generate({ version: 1, id: id, operation: op }))
      line = stdout.gets
      raise "EOF waiting for #{op}" unless line
      env_json = JSON.parse(line)
      raise "mismatched id #{env_json["id"]}" unless env_json["id"] == id
      raise "unexpected error #{env_json["error"]}" if env_json["error"]
      env_json["result"]
    end
    ping = req.call("p1", "health.ping")
    raise "bad ping #{ping}" unless ping["status"] == "ok" && ping["protocolVersion"] == 1
    status = req.call("p2", "kubeconfig.status")
    raise "bad disposable status #{status}" unless status["state"] == "missing" && status["source"] == "disposable" && status["contextCount"] == 0
    ctxs = req.call("p3", "context.list")
    raise "decoy leaked into context.list: #{ctxs}" unless ctxs == []
    stdin.close
    thr.join(3)
  end
' "$bundled_helper" "$smoke_dir/home"

# 6. Produce installable preview zip, checksum, and truthful manifest.
arch_tag=$(uname -m)
zip_name="K9k-preview-macos-${arch_tag}.zip"
zip_path="$outdir/$zip_name"
rm -f "$zip_path" "$zip_path.sha256"
ditto -c -k --keepParent "$preview_app" "$zip_path"
zip_sha=$(shasum -a 256 "$zip_path" | awk '{print $1}')
printf '%s  %s\n' "$zip_sha" "$zip_name" > "$zip_path.sha256"

manifest="$outdir/PREVIEW_MANIFEST.txt"
cat > "$manifest" <<EOF
K9k Local Installable Preview Manifest
======================================
Configuration:     $configuration
Bundle Path:       $preview_app
Archive Path:      $zip_path
Archive SHA-256:   $zip_sha

Bundle Metadata:
  CFBundleIdentifier:         $bundle_id
  CFBundleShortVersionString: $marketing_ver
  CFBundleVersion:            $build_ver
  LSMinimumSystemVersion:     $min_macos

Verified Executables:
  Contents/MacOS/K9k:          $app_arch
  Contents/Resources/k9k-core: $helper_arch

Code Signing Status (TRUTHFUL DISCLOSURE):
  Locally ad-hoc signed ONLY (codesign --sign -).
  Signing identities are absent; NOT Developer ID signed and NOT notarized.
  Verified with: codesign --verify --deep --strict

codesign -dvv summary:
$codesign_info

Bundled Helper Offline Check:
  PASSED under K9K_DISPOSABLE_ONLY=1 with decoy ~/.kube/config
  (health.ping=ok, kubeconfig.status=missing/disposable, context.list=[])

Safe Disposable Launch Example (Coordinator):
  iso=\$(mktemp -d "\${TMPDIR:-/tmp}/k9k-preview-home.XXXXXX")
  HOME="\$iso" XDG_CONFIG_HOME="\$iso/.config" K9K_DISPOSABLE_ONLY=1 \\
    open -W -n "$preview_app" --args --disposable-only --read-only \\
      --kubeconfig "$root/.local/kind-test/kubeconfig-personas.yaml"
EOF

echo "Verified locally ad-hoc signed preview ready:"
echo "  App bundle: $preview_app"
echo "  Archive:    $zip_path"
echo "  SHA-256:    $zip_sha"
echo "  Manifest:   $manifest"
