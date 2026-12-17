#!/bin/sh
# Non-mutating, zero-cluster audit of K9k's installer, packaging, CI, and
# disposable Kind fixture tooling. Safe to run in CI and isolated worktrees.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-tooling-audit.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

mkdir -p "$scratch/home/.kube" "$scratch/home/.config"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG="$scratch/nonexistent-kubeconfig.yaml"

# 1. POSIX shell and Ruby syntax checks for scripts in Scripts/.
for script in "$root"/Scripts/*.sh; do
  sh -n "$script"
done
for rb_script in "$root"/Scripts/kind-*.rb; do
  ruby -c "$rb_script" >/dev/null
done

# 2. Validate Homebrew cask template tokens, bundle identifier, and quarantine handling.
cask="$root/packaging/homebrew/k9k.rb.tmpl"
grep -q 'version "@VERSION@"' "$cask"
grep -q 'sha256 "@SHA256@"' "$cask"
grep -q 'K9k-#{version}-macos-arm64.zip' "$cask"
grep -q 'depends_on arch: :arm64' "$cask"
grep -q 'depends_on macos: :tahoe' "$cask"
grep -q 'postflight_steps do' "$cask"
grep -q 'com.k9k.app.plist' "$cask"

# 3. Validate all YAML fixture and workflow files parse cleanly.
ruby -ryaml -e '
  ARGV.each do |path|
    docs = YAML.load_stream(File.read(path))
    raise "#{path}: expected at least one YAML document" if docs.compact.empty?
  end
' "$root"/TestCluster/*.yaml "$root"/.github/workflows/*.yml

# 4. Ensure TestCluster/fixtures.yaml does not mix CustomResourceDefinition with
#    an instance of that CRD (which races on first apply).
if grep -q '^kind: Widget$' "$root/TestCluster/fixtures.yaml"; then
  echo "TestCluster/fixtures.yaml must not contain Widget CRs alongside its CRD; place CRs in fixtures-custom-resources.yaml." >&2
  exit 1
fi
grep -q '^kind: Widget$' "$root/TestCluster/fixtures-custom-resources.yaml"

# 5. Exercise dry-run mode of every disposable Kind script (zero cluster calls).
for kind_script in kind-up.sh kind-seed.sh kind-smoke.sh kind-down.sh; do
  env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
    -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u DOCKER_HOST \
    K9K_KIND_DIR="$scratch/kind-dry-run" \
    "$root/Scripts/$kind_script" --dry-run >/dev/null
done

# 6. Comprehensive offline disposable Kind negative-guard & smoke driver tests.
"$root/Scripts/kind-tooling-test.sh" >/dev/null

# 7. Release packager and local preview packager dry-run / validation guards.
if "$root/Scripts/package-release.sh" "not-a-version" "$scratch/dist" >/dev/null 2>&1; then
  echo "package-release.sh failed to reject invalid version" >&2
  exit 1
fi
"$root/Scripts/package-preview.sh" --dry-run "$scratch/preview" >/dev/null
if "$root/Scripts/package-preview.sh" --configuration Invalid "$scratch/preview" >/dev/null 2>&1; then
  echo "package-preview.sh failed to reject invalid configuration" >&2
  exit 1
fi

echo "Installer and fixture tooling audit passed."
