#!/bin/sh
# Non-mutating, zero-cluster audit of K9k's installer, packaging, CI, and
# disposable Kind fixture tooling. Safe to run in CI and isolated worktrees.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-tooling-audit.XXXXXX")
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$scratch/home/.kube" "$scratch/home/.config"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG="$scratch/nonexistent-kubeconfig.yaml"
for _k in $(env | awk -F= '$1 ~ /^[Kk][Uu][Bb][Ee][Cc][Tt][Ll]_[A-Za-z0-9_]*$/ { print $1 }'); do
  unset "$_k"
done

audit_hygiene() {
  for hygiene_file in \
    "$root/packaging/homebrew/k9k.rb.tmpl" \
    "$root/README.md" \
    "$root/Docs/LOCAL_PREVIEW_DEMO.md" \
    "$root/.github/workflows/release.yml"
  do
    if [ ! -f "$hygiene_file" ]; then
      echo "Missing file for hygiene audit: $hygiene_file" >&2
      exit 1
    fi
    if grep -Eqi 'xattr\b|com\.apple\.quarantine|spctl[[:space:]]+--master-disable|right-click[,[:space:]]+Open' "$hygiene_file"; then
      echo "Refusing quarantine/Gatekeeper bypass reference in $hygiene_file" >&2
      exit 1
    fi
  done
}

# Docs-only mode runs the checks that read documentation. It needs no macOS
# tools, so CI can run it on Linux for docs-only pull requests.
if [ "${1:-}" = "--docs-only" ]; then
  audit_hygiene
  "$root/Scripts/test-preview-safety.sh" --docs-only
  echo "Documentation audit passed."
  exit 0
fi

# 1. POSIX shell, ShellCheck, and Ruby syntax checks for scripts in Scripts/.
for script in "$root"/Scripts/*.sh; do
  sh -n "$script"
done
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -s sh "$root"/Scripts/*.sh
fi
for rb_script in "$root"/Scripts/kind-*.rb "$root"/Scripts/lib/*.rb; do
  ruby -c "$rb_script" >/dev/null
done

# 2. Validate Homebrew cask template tokens, bundle identifier, Ruby syntax (unsigned & notarized), and absence of quarantine bypasses.
cask="$root/packaging/homebrew/k9k.rb.tmpl"
grep -q 'version "@VERSION@"' "$cask"
grep -q 'sha256 "@SHA256@"' "$cask"
grep -q 'K9k-#{version}-macos-arm64.zip' "$cask"
grep -q 'depends_on arch: :arm64' "$cask"
grep -q 'depends_on macos: :tahoe' "$cask"
grep -q 'com.k9k.app.plist' "$cask"
if grep -q 'postflight_steps' "$cask"; then
  echo "Homebrew cask template must not include postflight_steps quarantine bypasses: $cask" >&2
  exit 1
fi
rendered_cask="$scratch/k9k.rb"
sed -e '/^# @UNSIGNED_CAVEATS_START@$/d' \
    -e '/^# @UNSIGNED_CAVEATS_END@$/d' \
    -e 's|@VERSION@|0.1.0|g' \
    -e 's|@SHA256@|0000000000000000000000000000000000000000000000000000000000000000|g' \
    "$cask" > "$rendered_cask"
ruby -c "$rendered_cask" >/dev/null
rendered_cask_notarized="$scratch/k9k-notarized.rb"
sed -e '/^# @UNSIGNED_CAVEATS_START@$/,/^# @UNSIGNED_CAVEATS_END@$/d' \
    -e 's|@VERSION@|0.1.0|g' \
    -e 's|@SHA256@|0000000000000000000000000000000000000000000000000000000000000000|g' \
    "$cask" > "$rendered_cask_notarized"
ruby -c "$rendered_cask_notarized" >/dev/null

audit_hygiene

# 3. Validate all YAML fixture, workflow, Dependabot, and issue template files parse cleanly.
ruby -ryaml -e '
  ARGV.each do |path|
    docs = YAML.load_stream(File.read(path))
    raise "#{path}: expected at least one YAML document" if docs.compact.empty?
  end
' "$root"/TestCluster/*.yaml "$root"/.github/workflows/*.yml "$root/.github/dependabot.yml" "$root"/.github/ISSUE_TEMPLATE/*.yml

# 4. Ensure TestCluster/fixtures.yaml does not mix CustomResourceDefinition with
#    an instance of that CRD (which races on first apply).
if grep -q '^kind: Widget$' "$root/TestCluster/fixtures.yaml"; then
  echo "TestCluster/fixtures.yaml must not contain Widget CRs alongside its CRD; place CRs in fixtures-custom-resources.yaml." >&2
  exit 1
fi
grep -q '^kind: Widget$' "$root/TestCluster/fixtures-custom-resources.yaml"

# 5. Exercise dry-run mode of every disposable Kind script (zero cluster calls).
for kind_script in kind-up.sh kind-seed.sh kind-smoke.sh kind-down.sh; do
  ruby -e '
    kind_dir, script = ARGV
    clean_env = {
      "HTTP_PROXY" => nil, "HTTPS_PROXY" => nil, "ALL_PROXY" => nil,
      "http_proxy" => nil, "https_proxy" => nil, "all_proxy" => nil,
      "KUBERNETES_MASTER" => nil, "KUBERNETES_SERVICE_HOST" => nil,
      "KUBERNETES_SERVICE_PORT" => nil, "DOCKER_HOST" => nil,
      "K9K_KIND_DIR" => kind_dir,
    }
    ENV.keys.each { |k| clean_env[k] = nil if k.match?(/\AKUBECTL_/i) }
    exec(clean_env, script, "--dry-run")
  ' "$scratch/kind-dry-run" "$root/Scripts/$kind_script" >/dev/null
done

# 6. Comprehensive offline disposable Kind negative-guard & smoke driver tests.
"$root/Scripts/kind-tooling-test.sh" >/dev/null

# 7. Release packager, local preview packager, and archive qualification dry-run / validation guards.
if "$root/Scripts/package-release.sh" "not-a-version" "$scratch/dist" >/dev/null 2>&1; then
  echo "package-release.sh failed to reject invalid version" >&2
  exit 1
fi
sh "$root/Scripts/qualify-preview-archive.sh" --dry-run "$scratch/dry-run-preview.zip" >/dev/null
"$root/Scripts/test-preview-safety.sh" >/dev/null

echo "Installer and fixture tooling audit passed."
