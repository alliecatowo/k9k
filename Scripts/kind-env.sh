#!/bin/sh
# Shared safety defaults and strict offline guards for disposable Kind scripts.
# Sourced by Scripts/kind-*.sh after `root` is defined.
# Guarantees:
#   - Never reads, writes, or modifies $HOME/.kube/config.
#   - Rejects symlinks, path aliasing, proxy overrides, external cluster/env
#     overrides, exec auth, remote/non-loopback endpoints, and non-disposable
#     or ambiguous contexts BEFORE any mutation or network/tool call.

K9K_KIND_CLUSTER="${K9K_KIND_CLUSTER:-k9k-test}"
# shellcheck disable=SC2034
K9K_KIND_CONTEXT="kind-${K9K_KIND_CLUSTER}"
K9K_KIND_DIR="${K9K_KIND_DIR:-$root/.local/kind-test}"
K9K_KIND_KUBECONFIG="${K9K_KIND_KUBECONFIG:-$K9K_KIND_DIR/kubeconfig.yaml}"
K9K_KIND_PERSONAS_KUBECONFIG="${K9K_KIND_PERSONAS_KUBECONFIG:-$K9K_KIND_DIR/kubeconfig-personas.yaml}"
K9K_KIND_GUARD="$root/Scripts/kind-guard.rb"

k9k_require_ruby() {
  if ! command -v ruby >/dev/null 2>&1; then
    echo "ruby is required for disposable Kind safety guards." >&2
    exit 1
  fi
}

k9k_assert_safe_kind_env() {
  k9k_require_ruby
  ruby "$K9K_KIND_GUARD" paths \
    "$root" \
    "$K9K_KIND_CLUSTER" \
    "$K9K_KIND_DIR" \
    "$K9K_KIND_KUBECONFIG" \
    "$K9K_KIND_PERSONAS_KUBECONFIG"
}

k9k_validate_kind_config() {
  k9k_require_ruby
  ruby "$K9K_KIND_GUARD" kind-config "$1" "$K9K_KIND_CLUSTER"
}

k9k_validate_kubeconfig() {
  k9k_require_ruby
  ruby "$K9K_KIND_GUARD" kubeconfig "$1" "$2" "$K9K_KIND_CLUSTER"
}

k9k_assert_regular_non_symlink() {
  k9k_require_ruby
  ruby "$K9K_KIND_GUARD" regular-file "$1" "$2"
}
