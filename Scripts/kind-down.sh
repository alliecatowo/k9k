#!/bin/sh
# Destroys the disposable local Kind cluster and cleans up isolated state under
# .local/kind-test/ without touching ~/.kube/config.
# Usage: Scripts/kind-down.sh [--dry-run]
set -eu

dry_run=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    *) echo "Unknown argument: $arg (usage: kind-down.sh [--dry-run])" >&2; exit 1 ;;
  esac
done

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=Scripts/kind-env.sh
. "$root/Scripts/kind-env.sh"
k9k_assert_safe_kind_env

validate_kind_dir_entries() {
  if [ ! -e "$K9K_KIND_DIR" ] && [ ! -L "$K9K_KIND_DIR" ]; then
    return 0
  fi
  ruby -e '
    kind_dir, kc_path, personas_path = ARGV
    def fail_dir(msg)
      warn "kind-down: #{msg}"
      exit 1
    end
    stat = File.lstat(kind_dir)
    fail_dir("Refusing symlink K9K_KIND_DIR: #{kind_dir}") if stat.symlink?
    fail_dir("K9K_KIND_DIR is not a directory: #{kind_dir}") unless stat.directory?

    real_dir = File.realpath(kind_dir)
    allowed = {
      ".k9k-kind-dir" => true,
      "kubeconfig.yaml" => true,
      "kubeconfig-personas.yaml" => true,
    }
    [kc_path, personas_path].each do |p|
      parent = File.dirname(File.expand_path(p))
      if File.directory?(parent) && File.realpath(parent) == real_dir
        allowed[File.basename(p)] = true
      end
    end

    Dir.children(kind_dir).each do |entry|
      full = File.join(kind_dir, entry)
      estat = File.lstat(full)
      fail_dir("Refusing to remove K9K_KIND_DIR containing symlink #{entry.inspect}: #{full}") if estat.symlink?
      fail_dir("Refusing to remove K9K_KIND_DIR containing unexpected subdirectory #{entry.inspect}: #{full}") if estat.directory?
      unless allowed.key?(entry) || entry.match?(/\A\.kubeconfig-personas\.[A-Za-z0-9._-]+\z/)
        fail_dir("Refusing to remove K9K_KIND_DIR #{kind_dir} containing unrelated entry #{entry.inspect}.")
      end
    end
  ' "$K9K_KIND_DIR" "$K9K_KIND_KUBECONFIG" "$K9K_KIND_PERSONAS_KUBECONFIG"
}

# Validate existing directory contents and kubeconfig files before any deletion
# or Kind invocation so unrelated files, tampered/remote configs, or symlinks
# are rejected. Allow retiring a 0-byte or truncated partial kubeconfig left by
# an interrupted kind-up.sh without bypassing checks on parseable configs.
validate_kind_dir_entries

partial_kubeconfig=false
if [ -e "$K9K_KIND_KUBECONFIG" ] || [ -L "$K9K_KIND_KUBECONFIG" ]; then
  k9k_assert_regular_non_symlink "$K9K_KIND_KUBECONFIG" "K9K_KIND_KUBECONFIG"
  kc_state=$(ruby -ryaml -rpsych -e '
    path = ARGV[0]
    stat = File.lstat(path)
    if stat.nlink > 1
      warn "kind-down: Refusing hardlinked K9K_KIND_KUBECONFIG (nlink=#{stat.nlink}): #{path}"
      exit 2
    end
    content = File.read(path)
    if content.strip.empty?
      puts "partial"
      exit 0
    end
    begin
      stream = Psych.parse_stream(content)
      if stream.is_a?(Psych::Nodes::Stream) && stream.children.length >= 1
        puts "validate"
        exit 0
      end
    rescue Psych::SyntaxError
      loopback_re = %r{\Ahttps://(?:\[::1\]|127\.0\.0\.1):(\d{1,5})/?\z}
      content.scan(%r{https?://[^\s"\x27<>]+}) do |url|
        cleaned = url.sub(/[,\]\}]+\z/, "")
        unless loopback_re.match?(cleaned)
          warn "kind-down: Refusing truncated kubeconfig containing non-loopback or non-HTTPS server endpoint."
          exit 2
        end
      end
      puts "partial"
      exit 0
    end
    puts "validate"
  ' "$K9K_KIND_KUBECONFIG")
  if [ "$kc_state" = "partial" ]; then
    partial_kubeconfig=true
  else
    k9k_validate_kubeconfig admin "$K9K_KIND_KUBECONFIG"
  fi
fi
if [ -e "$K9K_KIND_PERSONAS_KUBECONFIG" ] || [ -L "$K9K_KIND_PERSONAS_KUBECONFIG" ]; then
  k9k_assert_regular_non_symlink "$K9K_KIND_PERSONAS_KUBECONFIG" "K9K_KIND_PERSONAS_KUBECONFIG"
fi

if [ "$dry_run" = "true" ]; then
  echo "[dry-run] Would destroy disposable Kind cluster:"
  echo "  cluster:    $K9K_KIND_CLUSTER"
  echo "  kubeconfig: $K9K_KIND_KUBECONFIG"
  echo "  state dir:  $K9K_KIND_DIR (~/.kube/config untouched)"
  exit 0
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "kind is required. Install it or run 'mise install'." >&2
  exit 1
fi

if [ "$partial_kubeconfig" = "true" ]; then
  rm -f "$K9K_KIND_KUBECONFIG"
fi

existing_clusters=$(env -u KUBECONFIG kind get clusters)
if printf '%s\n' "$existing_clusters" | grep -Fxq "$K9K_KIND_CLUSTER"; then
  env -u KUBECONFIG kind delete cluster \
    --name "$K9K_KIND_CLUSTER" \
    --kubeconfig "$K9K_KIND_KUBECONFIG"
fi

validate_kind_dir_entries
rm -f "$K9K_KIND_KUBECONFIG" "$K9K_KIND_PERSONAS_KUBECONFIG"
rm -rf "$K9K_KIND_DIR"
echo "Destroyed disposable Kind cluster '$K9K_KIND_CLUSTER' and removed $K9K_KIND_DIR."
