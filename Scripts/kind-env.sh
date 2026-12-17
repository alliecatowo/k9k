#!/bin/sh
# Shared safety defaults and path guards for disposable Kind test scripts.
# Sourced by Scripts/kind-*.sh after `root` is defined.
# Guarantee: never reads, writes, or modifies $HOME/.kube/config.

K9K_KIND_CLUSTER="${K9K_KIND_CLUSTER:-k9k-test}"
K9K_KIND_CONTEXT="kind-${K9K_KIND_CLUSTER}"
K9K_KIND_DIR="${K9K_KIND_DIR:-$root/.local/kind-test}"
K9K_KIND_KUBECONFIG="${K9K_KIND_KUBECONFIG:-$K9K_KIND_DIR/kubeconfig.yaml}"
K9K_KIND_PERSONAS_KUBECONFIG="${K9K_KIND_PERSONAS_KUBECONFIG:-$K9K_KIND_DIR/kubeconfig-personas.yaml}"

k9k_normalize_path() {
  target="$1"
  parent=$(dirname -- "$target")
  base=$(basename -- "$target")
  if [ -d "$parent" ]; then
    parent=$(CDPATH= cd -- "$parent" && pwd)
  fi
  printf '%s/%s' "$parent" "$base"
}

k9k_assert_safe_kind_env() {
  case "$K9K_KIND_CLUSTER" in
    k9k-*) ;;
    *)
      echo "Refusing to operate on cluster '$K9K_KIND_CLUSTER': disposable cluster names must start with 'k9k-'." >&2
      exit 1
      ;;
  esac

  for candidate in "$K9K_KIND_KUBECONFIG" "$K9K_KIND_PERSONAS_KUBECONFIG"; do
    if [ -z "$candidate" ]; then
      echo "Disposable kind kubeconfig path must not be empty." >&2
      exit 1
    fi
    case "$candidate" in
      *:*)
        echo "Disposable kind kubeconfig path must be a single isolated file, not a path list: $candidate" >&2
        exit 1
        ;;
    esac
    normalized=$(k9k_normalize_path "$candidate")
    user_kube_dir="${HOME:-/nonexistent}/.kube"
    if [ -d "$user_kube_dir" ]; then
      user_kube_dir=$(CDPATH= cd -- "$user_kube_dir" && pwd)
    fi
    case "$normalized" in
      "$user_kube_dir"|"$user_kube_dir"/*)
        echo "Refusing to use kubeconfig inside user HOME/.kube: $normalized" >&2
        exit 1
        ;;
    esac
  done
}
