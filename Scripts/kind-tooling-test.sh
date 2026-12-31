#!/bin/sh
# Strictly offline harness test suite for K9k's disposable Kind scripts, safety
# guards, and sequential 8-scenario smoke driver.
# Uses ONLY invented temporary files, isolated HOME, failing sentinel stubs for
# kind/kubectl/docker, and a synthetic offline k9k-core stub. Zero cluster,
# real kubeconfig, or real container/CLI access.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/k9k-kind-harness.XXXXXX")
cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Isolate HOME and block any accidental inheritance of host proxy/k8s/docker overrides.
mkdir -p "$scratch/home/.kube" "$scratch/home/.config" "$scratch/stub-bin" "$scratch/fixtures"
export HOME="$scratch/home"
export XDG_CONFIG_HOME="$scratch/home/.config"
export KUBECONFIG="$scratch/external-unrelated-kubeconfig.yaml"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy \
  KUBERNETES_MASTER KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT \
  KUBECTL_CONTEXT KUBECTL_CLUSTER KUBECTL_USER KUBECTL_SERVER \
  DOCKER_HOST
for _k in $(env | awk -F= '$1 ~ /^[Kk][Uu][Bb][Ee][Cc][Tt][Ll]_[A-Za-z0-9_]*$/ { print $1 }'); do
  unset "$_k"
done

sentinel_log="$scratch/sentinel-invoked.log"

# Failing sentinel binaries prove rejected calls never invoke kind, kubectl, or docker.
for tool in kind kubectl docker; do
  cat > "$scratch/stub-bin/$tool" <<EOF
#!/bin/sh
printf '%s %s\n' "$tool" "\$*" >> "$sentinel_log"
exit 99
EOF
  chmod +x "$scratch/stub-bin/$tool"
done
export PATH="$scratch/stub-bin:$PATH"

passed=0

fail_test() {
  echo "FAIL: $1" >&2
  exit 1
}

assert_sentinel_untouched() {
  label="$1"
  if [ -e "$sentinel_log" ]; then
    echo "Unexpected tool invocation during '$label':" >&2
    cat "$sentinel_log" >&2
    exit 1
  fi
}

assert_ok() {
  label="$1"
  shift
  if ! "$@" >"$scratch/last.out" 2>"$scratch/last.err"; then
    echo "FAIL (expected success): $label" >&2
    cat "$scratch/last.err" >&2
    exit 1
  fi
  assert_sentinel_untouched "$label"
  passed=$((passed + 1))
}

assert_rejected() {
  label="$1"
  expect_pattern="$2"
  shift 2
  if "$@" >"$scratch/last.out" 2>"$scratch/last.err"; then
    echo "FAIL (expected rejection): $label" >&2
    cat "$scratch/last.out" >&2
    exit 1
  fi
  assert_sentinel_untouched "$label"
  if [ -n "$expect_pattern" ] && ! grep -Eq "$expect_pattern" "$scratch/last.err"; then
    echo "FAIL (unexpected error message for '$label'): expected /$expect_pattern/" >&2
    cat "$scratch/last.err" >&2
    exit 1
  fi
  passed=$((passed + 1))
}

# Synthetic canary secrets (strictly invented, never real).
CANARY_CA="azlrLXN5bnRoZXRpYy1jYS1jYW5hcnktZGF0YS1vbmx5"
CANARY_CERT="azlrLXN5bnRoZXRpYy1jbGllbnQtY2VydC1jYW5hcnk="
CANARY_KEY="azlrLXN5bnRoZXRpYy1jbGllbnQta2V5LWNhbmFyeQ=="
CANARY_TOK_NS="k9k-synthetic-token-ns-scoped-canary-0001"
CANARY_TOK_LOGS="k9k-synthetic-token-logs-denied-canary-0002"
CANARY_TOK_ROLLOUT="k9k-synthetic-token-rollout-ro-canary-0003"

write_valid_admin_kc() {
  target="$1"
  server="${2:-https://127.0.0.1:54321}"
  cat > "$target" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: $server
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      client-certificate-data: $CANARY_CERT
      client-key-data: $CANARY_KEY
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
  chmod 600 "$target"
}

write_valid_personas_kc() {
  target="$1"
  server="${2:-https://127.0.0.1:54321}"
  cat > "$target" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: $server
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      client-certificate-data: $CANARY_CERT
      client-key-data: $CANARY_KEY
  - name: k9k-ns-scoped
    user:
      token: $CANARY_TOK_NS
  - name: k9k-logs-denied
    user:
      token: $CANARY_TOK_LOGS
  - name: k9k-rollout-readonly
    user:
      token: $CANARY_TOK_ROLLOUT
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
      namespace: k9k-fixtures
  - name: k9k-ns-scoped
    context:
      cluster: kind-k9k-test
      user: k9k-ns-scoped
      namespace: k9k-fixtures
  - name: k9k-logs-denied
    context:
      cluster: kind-k9k-test
      user: k9k-logs-denied
      namespace: k9k-fixtures
  - name: k9k-rollout-readonly
    context:
      cluster: kind-k9k-test
      user: k9k-rollout-readonly
      namespace: k9k-fixtures
  - name: k9k-broken-ref
    context:
      cluster: missing-cluster
      user: missing-user
      namespace: k9k-fixtures
EOF
  chmod 600 "$target"
}

# ---------------------------------------------------------------------------
# 1. Positive dry-runs & valid loopback kubeconfig fixtures
# ---------------------------------------------------------------------------
clean_dir="$scratch/clean-kind-dir"
assert_ok "kind-up --dry-run (clean)" env K9K_KIND_DIR="$clean_dir" "$root/Scripts/kind-up.sh" --dry-run
assert_ok "kind-seed --dry-run (clean)" env K9K_KIND_DIR="$clean_dir" "$root/Scripts/kind-seed.sh" --dry-run
assert_ok "kind-smoke --dry-run (clean)" env K9K_KIND_DIR="$clean_dir" "$root/Scripts/kind-smoke.sh" --dry-run
assert_ok "kind-down --dry-run (clean)" env K9K_KIND_DIR="$clean_dir" "$root/Scripts/kind-down.sh" --dry-run
assert_ok "kind-up --dry-run allows local unix DOCKER_HOST" \
  env K9K_KIND_DIR="$clean_dir" DOCKER_HOST="unix:///tmp/colima.sock" "$root/Scripts/kind-up.sh" --dry-run

valid_dir="$scratch/valid-kind-dir"
mkdir -p "$valid_dir"
printf 'K9k disposable Kind state directory (k9k-test)\n' > "$valid_dir/.k9k-kind-dir"
write_valid_admin_kc "$valid_dir/kubeconfig.yaml" "https://127.0.0.1:54321"
write_valid_personas_kc "$valid_dir/kubeconfig-personas.yaml" "https://127.0.0.1:54321"
assert_ok "kind-seed --dry-run accepts valid loopback IPv4 admin kubeconfig" \
  env K9K_KIND_DIR="$valid_dir" "$root/Scripts/kind-seed.sh" --dry-run
assert_ok "kind-smoke --dry-run accepts valid loopback IPv4 personas kubeconfig" \
  env K9K_KIND_DIR="$valid_dir" "$root/Scripts/kind-smoke.sh" --dry-run
assert_ok "kind-down --dry-run accepts valid loopback IPv4 admin kubeconfig" \
  env K9K_KIND_DIR="$valid_dir" "$root/Scripts/kind-down.sh" --dry-run

# Interrupted kind-up.sh recovery: 0-byte and truncated loopback kubeconfig
# can be retired safely by kind-down.sh, while truncated remote endpoints fail.
partial_empty_dir="$scratch/partial-empty-kind-dir"
mkdir -p "$partial_empty_dir"
printf 'K9k disposable Kind state directory (k9k-test)\n' > "$partial_empty_dir/.k9k-kind-dir"
: > "$partial_empty_dir/kubeconfig.yaml"
assert_ok "kind-down --dry-run allows retiring 0-byte partial kubeconfig" \
  env K9K_KIND_DIR="$partial_empty_dir" "$root/Scripts/kind-down.sh" --dry-run

partial_trunc_dir="$scratch/partial-trunc-kind-dir"
mkdir -p "$partial_trunc_dir"
printf 'K9k disposable Kind state directory (k9k-test)\n' > "$partial_trunc_dir/.k9k-kind-dir"
printf 'apiVersion: v1\nclusters:\n  - cluster:\n      server: https://127.0.0.1:54321\n      bad: [unterminated\n' > "$partial_trunc_dir/kubeconfig.yaml"
assert_ok "kind-down --dry-run allows retiring truncated loopback kubeconfig" \
  env K9K_KIND_DIR="$partial_trunc_dir" "$root/Scripts/kind-down.sh" --dry-run

partial_remote_dir="$scratch/partial-remote-kind-dir"
mkdir -p "$partial_remote_dir"
printf 'K9k disposable Kind state directory (k9k-test)\n' > "$partial_remote_dir/.k9k-kind-dir"
printf 'apiVersion: v1\nclusters:\n  - cluster:\n      server: https://api.prod.example.com:6443\n      bad: [unterminated\n' > "$partial_remote_dir/kubeconfig.yaml"
assert_rejected "kind-down rejects truncated kubeconfig with remote endpoint" "non-loopback or non-HTTPS" \
  env K9K_KIND_DIR="$partial_remote_dir" "$root/Scripts/kind-down.sh" --dry-run

ipv6_dir="$scratch/ipv6-kind-dir"
mkdir -p "$ipv6_dir"
write_valid_admin_kc "$ipv6_dir/kubeconfig.yaml" "https://[::1]:54321"
write_valid_personas_kc "$ipv6_dir/kubeconfig-personas.yaml" "https://[::1]:54321"
assert_ok "kind-guard accepts explicit IPv6 loopback admin kubeconfig" \
  ruby "$root/Scripts/kind-guard.rb" kubeconfig admin "$ipv6_dir/kubeconfig.yaml" k9k-test
assert_ok "kind-guard accepts explicit IPv6 loopback personas kubeconfig" \
  ruby "$root/Scripts/kind-guard.rb" kubeconfig personas "$ipv6_dir/kubeconfig-personas.yaml" k9k-test

# ---------------------------------------------------------------------------
# 2. Negative symlink, path aliasing, and cluster-name guards
# ---------------------------------------------------------------------------
mkdir -p "$scratch/real-dir" "$scratch/link-target-dir"
ln -s "$scratch/real-dir" "$scratch/sym-dir"
ln -s "$valid_dir/kubeconfig.yaml" "$scratch/real-dir/sym-kc.yaml"
ln -s "$valid_dir/kubeconfig-personas.yaml" "$scratch/real-dir/sym-personas.yaml"
ln -s "$root/TestCluster/kind.yaml" "$scratch/real-dir/sym-kind.yaml"

assert_rejected "reject symlink K9K_KIND_DIR" "symlink" \
  env K9K_KIND_DIR="$scratch/sym-dir" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject symlink K9K_KIND_KUBECONFIG" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/real-dir/sym-kc.yaml" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject symlink K9K_KIND_PERSONAS_KUBECONFIG" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_PERSONAS_KUBECONFIG="$scratch/real-dir/sym-personas.yaml" "$root/Scripts/kind-smoke.sh" --dry-run
assert_rejected "reject symlink parent in K9K_KIND_KUBECONFIG" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/sym-dir/kubeconfig.yaml" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject symlink/.. traversal aliasing in K9K_KIND_KUBECONFIG" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/sym-dir/../clean-kind-dir/kubeconfig.yaml" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject symlink K9K_KIND_PERSONAS_KUBECONFIG in kind-down.sh" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_PERSONAS_KUBECONFIG="$scratch/real-dir/sym-personas.yaml" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject symlink kind.yaml" "symlink" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_CONFIG="$scratch/real-dir/sym-kind.yaml" "$root/Scripts/kind-up.sh" --dry-run

# Hardlink aliasing test
write_valid_admin_kc "$scratch/real-dir/origin-kc.yaml"
ln "$scratch/real-dir/origin-kc.yaml" "$scratch/real-dir/hardlink-kc.yaml"
assert_rejected "reject hardlinked K9K_KIND_KUBECONFIG" "hardlinked" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/real-dir/hardlink-kc.yaml" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject hardlinked kubeconfig in kind-guard" "hardlinked" \
  ruby "$root/Scripts/kind-guard.rb" kubeconfig admin "$scratch/real-dir/hardlink-kc.yaml" k9k-test

assert_rejected "reject HOME/.kube/config via .. traversal" "HOME/\.kube" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$HOME/.config/../.kube/config" "$root/Scripts/kind-up.sh" --dry-run

# Indirect HOME/.kube symlink aliasing test
alt_home="$scratch/alt-home"
mkdir -p "$alt_home" "$scratch/linked-kube-real"
ln -s "$scratch/linked-kube-real" "$alt_home/.kube"
assert_rejected "reject indirect symlinked HOME/.kube target aliasing" "HOME/\.kube" \
  env HOME="$alt_home" K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/linked-kube-real/config" "$root/Scripts/kind-up.sh" --dry-run

assert_rejected "reject identical admin and personas kubeconfig paths" "distinct" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$clean_dir/same.yaml" K9K_KIND_PERSONAS_KUBECONFIG="$clean_dir/same.yaml" "$root/Scripts/kind-up.sh" --dry-run

# Aliasing external KUBECONFIG entry (directly and through a symlink in KUBECONFIG)
touch "$scratch/ext-kc.yaml"
ln -s "$scratch/ext-kc.yaml" "$scratch/ext-kc-link.yaml"
assert_rejected "reject aliasing external KUBECONFIG directly" "aliasing external KUBECONFIG" \
  env KUBECONFIG="$scratch/ext-kc.yaml" K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/ext-kc.yaml" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject aliasing external KUBECONFIG via symlink" "aliasing external KUBECONFIG" \
  env KUBECONFIG="$scratch/ext-kc-link.yaml" K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$scratch/ext-kc.yaml" "$root/Scripts/kind-up.sh" --dry-run

assert_rejected "reject colon-delimited K9K_KIND_KUBECONFIG" "single path" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$clean_dir/a.yaml:$clean_dir/b.yaml" "$root/Scripts/kind-up.sh" --dry-run

assert_rejected "reject K9K_KIND_DIR equal to HOME" "HOME" \
  env K9K_KIND_DIR="$HOME" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject K9K_KIND_DIR equal to repo root" "unsafe K9K_KIND_DIR" \
  env K9K_KIND_DIR="$root" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject K9K_KIND_DIR inside tracked Scripts/" "must live under \.local/" \
  env K9K_KIND_DIR="$root/Scripts" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject K9K_KIND_DIR equal to /tmp" "unsafe K9K_KIND_DIR" \
  env K9K_KIND_DIR="/tmp" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject K9K_KIND_DIR equal to /Applications" "unsafe K9K_KIND_DIR" \
  env K9K_KIND_DIR="/Applications" "$root/Scripts/kind-down.sh" --dry-run

# Negative test: kind-down.sh refuses to delete unrelated user files inside K9K_KIND_DIR
unrelated_dir="$scratch/kind-dir-with-unrelated-file"
mkdir -p "$unrelated_dir"
printf 'K9k disposable Kind state directory (k9k-test)\n' > "$unrelated_dir/.k9k-kind-dir"
write_valid_admin_kc "$unrelated_dir/kubeconfig.yaml" "https://127.0.0.1:54321"
printf 'precious-unrelated-user-file\n' > "$unrelated_dir/important.txt"
assert_rejected "kind-down --dry-run refuses directory containing unrelated file" "unrelated entry" \
  env K9K_KIND_DIR="$unrelated_dir" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "kind-down refuses to delete directory containing unrelated file" "unrelated entry" \
  env K9K_KIND_DIR="$unrelated_dir" "$root/Scripts/kind-down.sh"
if [ ! -f "$unrelated_dir/important.txt" ] || [ "$(cat "$unrelated_dir/important.txt")" != "precious-unrelated-user-file" ]; then
  fail_test "kind-down modified or removed unrelated user file important.txt!"
fi
passed=$((passed + 1))

for bad_cluster in production default kind k9k k9k-BAD "k9k-test/evil"; do
  assert_rejected "reject non-disposable cluster name '$bad_cluster'" "non-disposable cluster" \
    env K9K_KIND_DIR="$clean_dir" K9K_KIND_CLUSTER="$bad_cluster" "$root/Scripts/kind-up.sh" --dry-run
done

# ---------------------------------------------------------------------------
# 3. Negative proxy, Kubernetes client override, and remote Docker guards
# ---------------------------------------------------------------------------
assert_rejected "reject HTTP_PROXY" "proxy override" \
  env K9K_KIND_DIR="$clean_dir" HTTP_PROXY="http://127.0.0.1:8080" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject HTTPS_PROXY" "proxy override" \
  env K9K_KIND_DIR="$clean_dir" HTTPS_PROXY="http://proxy.example:3128" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject ALL_PROXY" "proxy override" \
  env K9K_KIND_DIR="$clean_dir" ALL_PROXY="socks5://127.0.0.1:1080" "$root/Scripts/kind-smoke.sh" --dry-run
assert_rejected "reject lowercase https_proxy" "proxy override" \
  env K9K_KIND_DIR="$clean_dir" https_proxy="http://proxy.example:3128" "$root/Scripts/kind-down.sh" --dry-run
assert_rejected "reject KUBERNETES_MASTER" "Kubernetes client override" \
  env K9K_KIND_DIR="$clean_dir" KUBERNETES_MASTER="https://127.0.0.1:6443" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject KUBERNETES_SERVICE_HOST" "Kubernetes client override" \
  env K9K_KIND_DIR="$clean_dir" KUBERNETES_SERVICE_HOST="10.96.0.1" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject KUBECTL_CONTEXT" "Kubernetes client override" \
  env K9K_KIND_DIR="$clean_dir" KUBECTL_CONTEXT="prod-cluster" "$root/Scripts/kind-seed.sh" --dry-run
assert_rejected "reject remote tcp DOCKER_HOST" "non-local DOCKER_HOST" \
  env K9K_KIND_DIR="$clean_dir" DOCKER_HOST="tcp://192.0.2.10:2375" "$root/Scripts/kind-up.sh" --dry-run
assert_rejected "reject ssh DOCKER_HOST" "non-local DOCKER_HOST" \
  env K9K_KIND_DIR="$clean_dir" DOCKER_HOST="ssh://ops@remote-docker" "$root/Scripts/kind-up.sh" --dry-run

# ---------------------------------------------------------------------------
# 4. Negative kind.yaml guards (strictly invented YAML files)
# ---------------------------------------------------------------------------
cat > "$scratch/fixtures/kind-wrong-name.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: prod-cluster
EOF
assert_rejected "reject kind.yaml with mismatched cluster name" "does not match" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_CONFIG="$scratch/fixtures/kind-wrong-name.yaml" "$root/Scripts/kind-up.sh" --dry-run

cat > "$scratch/fixtures/kind-nonloopback.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: k9k-test
networking:
  apiServerAddress: 0.0.0.0
EOF
assert_rejected "reject kind.yaml with 0.0.0.0 apiServerAddress" "must be loopback" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_CONFIG="$scratch/fixtures/kind-nonloopback.yaml" "$root/Scripts/kind-up.sh" --dry-run

cat > "$scratch/fixtures/kind-multidoc.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: k9k-test
---
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: prod-cluster
EOF
assert_rejected "reject multi-document kind.yaml" "exactly one YAML document" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_CONFIG="$scratch/fixtures/kind-multidoc.yaml" "$root/Scripts/kind-up.sh" --dry-run

# ---------------------------------------------------------------------------
# 5. Negative kubeconfig guards (remote/ambiguous/proxy/exec/external auth)
#    All exercised on non-dry-run kind-seed/kind-smoke/kind-down too, proving
#    sentinel kubectl/kind are NEVER invoked!
# ---------------------------------------------------------------------------
bad_kc_dir="$scratch/bad-kcs"
mkdir -p "$bad_kc_dir"

for pair in \
  "remote-dns|https://api.prod.example.com:6443" \
  "lan-ip|https://10.0.0.15:6443" \
  "wildcard|https://0.0.0.0:6443" \
  "localhost-name|https://localhost:6443" \
  "http-plain|http://127.0.0.1:6443" \
  "userinfo|https://user:pass@127.0.0.1:6443" \
  "extra-path|https://127.0.0.1:6443/proxy"
do
  tag="${pair%%|*}"
  url="${pair#*|}"
  write_valid_admin_kc "$bad_kc_dir/$tag.yaml" "$url"
  assert_rejected "reject bad endpoint ($tag) before kubectl in kind-seed.sh" "non-loopback or non-HTTPS" \
    env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/$tag.yaml" "$root/Scripts/kind-seed.sh"
  assert_rejected "reject bad endpoint ($tag) before kind in kind-down.sh" "non-loopback or non-HTTPS" \
    env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/$tag.yaml" "$root/Scripts/kind-down.sh"
done

# cluster.proxy-url
cat > "$bad_kc_dir/proxy-url.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
      proxy-url: http://127.0.0.1:8888
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject cluster proxy-url" "proxy-url" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/proxy-url.yaml" "$root/Scripts/kind-seed.sh"

# cluster.certificate-authority file path
cat > "$bad_kc_dir/ca-file.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority: /tmp/external-ca.crt
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject external cluster certificate-authority path" "certificate-authority" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/ca-file.yaml" "$root/Scripts/kind-seed.sh"

# cluster.insecure-skip-tls-verify
cat > "$bad_kc_dir/insecure-tls.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      insecure-skip-tls-verify: true
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject insecure-skip-tls-verify" "insecure-skip-tls-verify" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/insecure-tls.yaml" "$root/Scripts/kind-seed.sh"

# exec auth
cat > "$bad_kc_dir/exec-auth.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1beta1
        command: /bin/echo
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject exec auth plugin" "exec" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/exec-auth.yaml" "$root/Scripts/kind-seed.sh"

# auth-provider
cat > "$bad_kc_dir/auth-provider.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      auth-provider:
        name: gcp
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject auth-provider" "auth-provider" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/auth-provider.yaml" "$root/Scripts/kind-seed.sh"

# impersonate
cat > "$bad_kc_dir/impersonate.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
      impersonate: system:admin
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject user impersonation" "impersonate" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/impersonate.yaml" "$root/Scripts/kind-seed.sh"

# tokenFile
cat > "$bad_kc_dir/token-file.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      tokenFile: /var/run/secrets/token
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject external tokenFile" "tokenFile" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/token-file.yaml" "$root/Scripts/kind-seed.sh"

# external client-certificate file
cat > "$bad_kc_dir/client-cert-path.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      client-certificate: /tmp/client.crt
      client-key: /tmp/client.key
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject external client-certificate path" "client-certificate" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/client-cert-path.yaml" "$root/Scripts/kind-seed.sh"

# ambiguous extra context in admin kubeconfig
cat > "$bad_kc_dir/ambiguous-contexts.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
  - name: prod-admin
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject ambiguous extra context in admin kubeconfig" "must contain only disposable context" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/ambiguous-contexts.yaml" "$root/Scripts/kind-seed.sh"

# non-disposable current-context
cat > "$bad_kc_dir/wrong-current.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: prod-context
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject non-disposable current-context" "current-context" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/wrong-current.yaml" "$root/Scripts/kind-seed.sh"

# duplicate YAML mapping keys
cat > "$bad_kc_dir/dup-keys.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: prod-context
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject duplicate YAML key in kubeconfig" "duplicate YAML key" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/dup-keys.yaml" "$root/Scripts/kind-seed.sh"

# personas kubeconfig missing a required persona
write_valid_admin_kc "$bad_kc_dir/incomplete-personas.yaml"
assert_rejected "reject incomplete personas kubeconfig before kind-smoke.sh" "do not match expected disposable personas" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_PERSONAS_KUBECONFIG="$bad_kc_dir/incomplete-personas.yaml" "$root/Scripts/kind-smoke.sh"

# cluster.proxyURL (camelCase)
cat > "$bad_kc_dir/proxy-camel.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
      proxyURL: http://127.0.0.1:8888
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject cluster proxyURL (camelCase)" "proxyURL" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/proxy-camel.yaml" "$root/Scripts/kind-seed.sh"

# basic username/password auth
cat > "$bad_kc_dir/basic-auth.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      username: admin
      password: synthetic-password-canary-9999
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
EOF
assert_rejected "reject basic username/password auth" "username" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/basic-auth.yaml" "$root/Scripts/kind-seed.sh"
if grep -Fq "synthetic-password-canary-9999" "$scratch/last.err"; then
  fail_test "kind-guard leaked password canary in stderr!"
fi
passed=$((passed + 1))

# YAML anchor/alias in kubeconfig
cat > "$bad_kc_dir/yaml-alias.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: &ctx kind-k9k-test
clusters:
  - name: *ctx
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: *ctx
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: *ctx
    context:
      cluster: *ctx
      user: *ctx
EOF
assert_rejected "reject YAML alias in kubeconfig" "YAML alias" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/yaml-alias.yaml" "$root/Scripts/kind-seed.sh"

# Multi-document YAML kubeconfig
cat > "$bad_kc_dir/multidoc-kc.yaml" <<EOF
apiVersion: v1
kind: Config
current-context: kind-k9k-test
clusters:
  - name: kind-k9k-test
    cluster:
      server: https://127.0.0.1:54321
      certificate-authority-data: $CANARY_CA
users:
  - name: kind-k9k-test
    user:
      token: $CANARY_TOK_NS
contexts:
  - name: kind-k9k-test
    context:
      cluster: kind-k9k-test
      user: kind-k9k-test
---
apiVersion: v1
kind: Config
current-context: prod-context
EOF
assert_rejected "reject multi-document kubeconfig" "exactly one YAML document" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/multidoc-kc.yaml" "$root/Scripts/kind-seed.sh"

# Malformed YAML containing canary token must NOT echo canary token in stderr
cat > "$bad_kc_dir/broken-yaml-canary.yaml" <<EOF
apiVersion: v1
users:
  - token: [$CANARY_TOK_NS
EOF
assert_rejected "reject broken YAML without leaking canary token" "syntax error" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_KUBECONFIG="$bad_kc_dir/broken-yaml-canary.yaml" "$root/Scripts/kind-seed.sh"
if grep -Fq "$CANARY_TOK_NS" "$scratch/last.err"; then
  fail_test "kind-guard leaked canary token on YAML syntax error!"
fi
passed=$((passed + 1))

# Tampered k9k-broken-ref pointing to live cluster instead of missing-cluster
sed 's/cluster: missing-cluster/cluster: kind-k9k-test/' "$valid_dir/kubeconfig-personas.yaml" > "$bad_kc_dir/tampered-broken-ref.yaml"
assert_rejected "reject tampered k9k-broken-ref persona binding" "expected 'missing-cluster'" \
  env K9K_KIND_DIR="$clean_dir" K9K_KIND_PERSONAS_KUBECONFIG="$bad_kc_dir/tampered-broken-ref.yaml" "$root/Scripts/kind-smoke.sh"

# ---------------------------------------------------------------------------
# 6. Negative existing-cluster-reuse guards in Scripts/kind-up.sh
# ---------------------------------------------------------------------------
# (a) Pre-existing isolated kubeconfig refuses reuse BEFORE calling kind.
assert_rejected "kind-up refuses pre-existing isolated kubeconfig without calling kind" "Refusing to reuse or overwrite" \
  env K9K_KIND_DIR="$valid_dir" "$root/Scripts/kind-up.sh"

# (b) Existing cluster reported by `kind get clusters` refuses reuse and NEVER calls create/export.
reuse_bin="$scratch/reuse-bin"
reuse_log="$scratch/reuse-kind.log"
mkdir -p "$reuse_bin"
cat > "$reuse_bin/kind" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$reuse_log"
if [ "\$1" = "get" ] && [ "\$2" = "clusters" ]; then
  printf 'k9k-test\n'
  exit 0
fi
exit 99
EOF
chmod +x "$reuse_bin/kind"

if env PATH="$reuse_bin:$PATH" K9K_KIND_DIR="$clean_dir" "$root/Scripts/kind-up.sh" >"$scratch/last.out" 2>"$scratch/last.err"; then
  fail_test "kind-up failed to reject existing Kind cluster"
fi
if ! grep -Fq "Refusing to reuse existing Kind cluster 'k9k-test'" "$scratch/last.err"; then
  echo "Unexpected stderr for existing-cluster guard:" >&2
  cat "$scratch/last.err" >&2
  exit 1
fi
if grep -Eq '^(create|export) ' "$reuse_log"; then
  echo "kind-up unexpectedly invoked create/export on existing cluster:" >&2
  cat "$reuse_log" >&2
  exit 1
fi
passed=$((passed + 1))

# (c) Failure cleanup trap removes partial kubeconfig if `kind create cluster` fails.
fail_create_bin="$scratch/fail-create-bin"
fail_create_dir="$scratch/fail-create-kind-dir"
mkdir -p "$fail_create_bin"
cat > "$fail_create_bin/kind" <<'EOF'
#!/bin/sh
if [ "$1" = "get" ] && [ "$2" = "clusters" ]; then
  exit 0
fi
if [ "$1" = "create" ] && [ "$2" = "cluster" ]; then
  kc=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--kubeconfig" ]; then
      shift
      kc="$1"
      break
    fi
    shift
  done
  if [ -n "$kc" ]; then
    printf 'apiVersion: v1\nclusters: [partial\n' > "$kc"
  fi
  exit 1
fi
exit 99
EOF
chmod +x "$fail_create_bin/kind"
if env PATH="$fail_create_bin:$PATH" K9K_KIND_DIR="$fail_create_dir" "$root/Scripts/kind-up.sh" >"$scratch/last.out" 2>"$scratch/last.err"; then
  fail_test "kind-up unexpectedly succeeded when kind create cluster failed"
fi
if [ -e "$fail_create_dir/kubeconfig.yaml" ]; then
  fail_test "kind-up failed to clean up partial kubeconfig after failed create"
fi
if [ ! -f "$fail_create_dir/.k9k-kind-dir" ]; then
  fail_test "kind-up did not write .k9k-kind-dir marker"
fi
passed=$((passed + 1))

# ---------------------------------------------------------------------------
# 7. Offline end-to-end Scripts/kind-smoke.sh suite with synthetic k9k-core stub
# ---------------------------------------------------------------------------
fake_core="$scratch/fake-k9k-core.rb"
cat > "$fake_core" <<'RUBY'
#!/usr/bin/ruby
require "json"
require "yaml"

abort "expected 'serve' argument" unless ARGV == ["serve"]

$stdout.sync = true
mode = ENV["FAKE_CORE_MODE"] || "normal"
read_only = false
kubeconfig_path = ENV["KUBECONFIG"].to_s
state = "missing"
active_context = ""
contexts = []
secrets_from_kc = []
endpoints_from_kc = []

def emit(obj)
  $stdout.write("#{JSON.generate(obj)}\n")
  $stdout.flush
end

def respond(id, result)
  emit({ "version" => 1, "id" => id, "type" => "response", "result" => result })
end

def respond_error(id, code, message, details = nil)
  err = { "code" => code, "message" => message }
  err["details"] = details unless details.nil?
  emit({ "version" => 1, "id" => id, "type" => "response", "error" => err })
end

def forbidden(id, verb, resource, group: "", version: "v1", subresource: "", namespace: "", scope: "cluster")
  details = {
    "category" => "forbidden",
    "statusCode" => 403,
    "reason" => "Forbidden",
    "verb" => verb,
    "version" => version,
    "resource" => resource,
    "scope" => scope,
  }
  details["group"] = group unless group.empty?
  details["subresource"] = subresource unless subresource.empty?
  details["namespace"] = namespace unless namespace.empty?
  respond_error(id, "kubernetes_error", "forbidden", details)
end

load_kc = lambda do |path|
  kubeconfig_path = path
  if !File.exist?(path)
    state = "missing"
    active_context = ""
    contexts = []
    next {
      "state" => "missing",
      "source" => "explicit",
      "paths" => [{ "path" => path, "exists" => false, "readable" => false }],
      "contextCount" => 0,
      "diagnostics" => [{ "code" => "kubeconfig_missing", "severity" => "error", "message" => "missing" }],
      "error" => "No kubeconfig file was found at the configured location.",
    }
  end

  begin
    doc = YAML.safe_load(File.read(path))
    raise "invalid" unless doc.is_a?(Hash) && doc["contexts"].is_a?(Array)
  rescue StandardError
    state = "invalid"
    active_context = ""
    contexts = []
    next {
      "state" => "invalid",
      "source" => "explicit",
      "paths" => [{ "path" => path, "exists" => true, "readable" => true }],
      "contextCount" => 0,
      "diagnostics" => [{ "code" => "kubeconfig_parse_error", "severity" => "error", "message" => "parse error" }],
      "error" => "Kubeconfig could not be parsed.",
    }
  end

  secrets_from_kc = Array(doc["users"]).map { |u| u.is_a?(Hash) ? u.dig("user", "token") : nil }.compact
  endpoints_from_kc = Array(doc["clusters"]).map { |c| c.is_a?(Hash) ? c.dig("cluster", "server") : nil }.compact
  active_context = doc["current-context"].to_s
  contexts = doc["contexts"].map do |entry|
    spec = entry["context"] || {}
    {
      "name" => entry["name"],
      "cluster" => spec["cluster"].to_s,
      "user" => spec["user"].to_s,
      "namespace" => spec["namespace"].to_s,
      "active" => entry["name"] == active_context,
    }
  end
  state = "ready"
  {
    "state" => "ready",
    "source" => "explicit",
    "paths" => [{ "path" => path, "exists" => true, "readable" => true }],
    "currentContext" => active_context,
    "activeContext" => active_context,
    "contextCount" => contexts.length,
    "diagnostics" => [],
  }
end

initial_status = load_kc.call(kubeconfig_path)

$stdin.each_line do |line|
  req = JSON.parse(line)
  id = req["id"]
  op = req["operation"]
  params = req["params"] || {}

  if mode == "stall" && op == "health.ping"
    sleep 5
    next
  end
  if mode == "mismatch_id" && op == "health.ping"
    respond("wrong-response-id", { "status" => "ok", "protocolVersion" => 1 })
    next
  end

  protected_ops = %w[resource.delete context.update deployment.rollback]
  if read_only && protected_ops.include?(op)
    # Fail loudly if smoke suite ever targets a real fixture name in read-only guard!
    target = params["name"] || params["replicaSet"] || ""
    if %w[application-settings web placeholder-credentials kind-k9k-test].include?(target)
      respond_error(id, "test_bug", "read-only guard targeted a real fixture")
      next
    end
    if mode == "allow_delete" && op == "resource.delete"
      respond(id, { "deleted" => true, "name" => target })
      next
    end
    respond_error(id, "read_only", "K9k is in read-only mode")
    next
  end

  case op
  when "health.ping"
    respond(id, { "status" => "ok", "protocolVersion" => 1 })
  when "kubeconfig.status"
    respond(id, initial_status)
  when "kubeconfig.reload"
    initial_status = load_kc.call(params["path"].to_s)
    respond(id, initial_status)
  when "policy.readOnly"
    read_only = params["enabled"] == true
    respond(id, { "enabled" => read_only })
  when "context.list"
    respond(id, contexts)
  when "context.inspect"
    name = params["name"].to_s
    msg_extra = (mode == "leak_secret" && !secrets_from_kc.empty?) ? " leaked=#{secrets_from_kc.first}" : ""
    if name == "k9k-broken-ref"
      respond(id, {
        "context" => contexts.find { |c| c["name"] == name },
        "cluster" => { "name" => "missing-cluster", "exists" => false, "usedBy" => ["k9k-broken-ref"] },
        "authInfo" => { "name" => "missing-user", "exists" => false, "usedBy" => ["k9k-broken-ref"] },
        "diagnostics" => [
          { "code" => "cluster_reference_missing", "severity" => "error", "message" => "missing cluster#{msg_extra}" },
          { "code" => "auth_reference_missing", "severity" => "error", "message" => "missing user" },
        ],
      })
    else
      respond_error(id, "kubernetes_error", "unknown context")
    end
  when "context.select"
    active_context = params["name"].to_s
    respond(id, { "selected" => active_context })
  when "namespace.list"
    if active_context == "kind-k9k-test"
      respond(id, ["default", "k9k-fixtures", "kube-system"])
    else
      forbidden(id, "list", "namespaces", scope: "cluster")
    end
  when "discovery.list"
    respond(id, [
      { "group" => "", "version" => "v1", "resource" => "pods", "kind" => "Pod", "namespaced" => true, "shortNames" => ["po"] },
      { "group" => "k9k.example.com", "version" => "v1alpha1", "resource" => "widgets", "kind" => "Widget", "namespaced" => true, "shortNames" => [] },
    ])
  when "resource.listPage"
    gvr = params["gvr"].to_s
    ns = params["namespace"].to_s
    if gvr == "v1/pods" && ns.empty? && active_context != "kind-k9k-test"
      forbidden(id, "list", "pods", scope: "cluster")
    elsif gvr == "v1/pods" && ns == "k9k-fixtures"
      respond(id, {
        "items" => [
          { "apiVersion" => "v1", "kind" => "Pod", "namespace" => "k9k-fixtures", "name" => "web-old-term", "uid" => "uid-pod-term", "status" => "Terminating" },
          { "apiVersion" => "v1", "kind" => "Pod", "namespace" => "k9k-fixtures", "name" => "web-7b9d4-abc12", "uid" => "uid-pod-web-1", "status" => "Running" },
        ],
        "resourceVersion" => "101",
      })
    elsif gvr == "apps/v1/deployments" && ns == "k9k-fixtures"
      respond(id, {
        "items" => [
          { "apiVersion" => "apps/v1", "kind" => "Deployment", "namespace" => "k9k-fixtures", "name" => "web", "uid" => "uid-deploy-web", "status" => "2/2" },
        ],
        "resourceVersion" => "102",
      })
    elsif gvr == "apps/v1/statefulsets" && ns == "k9k-fixtures"
      if active_context == "k9k-ns-scoped"
        forbidden(id, "list", "statefulsets", group: "apps", namespace: "k9k-fixtures", scope: "namespace")
      else
        respond(id, {
          "items" => [
            { "apiVersion" => "apps/v1", "kind" => "StatefulSet", "namespace" => "k9k-fixtures", "name" => "database", "uid" => "uid-sts-database", "status" => "Ready" },
          ],
          "resourceVersion" => "104",
        })
      end
    elsif gvr == "k9k.example.com/v1alpha1/widgets" && ns == "k9k-fixtures"
      respond(id, {
        "items" => [
          { "apiVersion" => "k9k.example.com/v1alpha1", "kind" => "Widget", "namespace" => "k9k-fixtures", "name" => "sample-widget", "uid" => "uid-widget-1", "status" => "Active" },
        ],
        "resourceVersion" => "103",
      })
    else
      respond_error(id, "kubernetes_error", "unexpected listPage #{gvr}/#{ns}")
    end
  when "resource.get"
    if active_context == "k9k-ns-scoped"
      forbidden(id, "get", "pods", namespace: "k9k-fixtures", scope: "namespace")
    else
      respond(id, {
        "apiVersion" => "v1",
        "kind" => "Pod",
        "metadata" => { "name" => params["name"], "namespace" => params["namespace"], "uid" => "uid-pod-web-1" },
        "spec" => { "containers" => [{ "name" => "web", "image" => "nginx:1.27-alpine" }] },
      })
    end
  when "resource.events"
    if active_context == "k9k-ns-scoped"
      forbidden(id, "list", "events", namespace: "k9k-fixtures", scope: "namespace")
    else
      respond(id, [
        { "namespace" => "k9k-fixtures", "type" => "Normal", "reason" => "Started", "message" => "Started container web", "count" => 1 },
      ])
    end
  when "logs.open"
    stream_id = req["streamID"].to_s
    if active_context == "k9k-ns-scoped" || active_context == "k9k-logs-denied"
      forbidden(id, "get", "pods", subresource: "log", namespace: "k9k-fixtures", scope: "namespace")
    else
      respond(id, { "streamID" => stream_id, "status" => "started" })
      emit({ "version" => 1, "streamID" => stream_id, "type" => "logs.data", "result" => { "line" => "nginx: synthetic startup ready" } })
      emit({ "version" => 1, "streamID" => stream_id, "type" => "logs.data", "result" => { "line" => "127.0.0.1 - GET / HTTP/1.1 200" } })
      emit({ "version" => 1, "streamID" => stream_id, "type" => "logs.closed", "result" => { "reason" => "completed" } })
    end
  when "rollout.history"
    group = params["group"].to_s.strip
    version = params["version"].to_s.strip
    resource = params["resource"].to_s.strip
    ns = params["namespace"].to_s.strip
    name = params["name"].to_s.strip
    expected_uid = params["expectedUID"].to_s.strip
    unless group == "apps" && version == "v1" && %w[deployments statefulsets daemonsets replicasets].include?(resource) && !ns.empty? && !name.empty? && !expected_uid.empty?
      respond_error(id, "invalid_params", "apps/v1 workload namespace, name, and expectedUID are required")
      next
    end
    if resource == "deployments"
      if active_context == "k9k-ns-scoped"
        forbidden(id, "get", "deployments", group: "apps", namespace: ns, scope: "namespace")
      elsif ns != "k9k-fixtures" || name != "web" || expected_uid != "uid-deploy-web"
        respond_error(id, "identity_mismatch", "manifest identity no longer matches the selected resource")
      else
        respond(id, {
          "workloadKind" => "Deployment",
          "workloadName" => "web",
          "namespace" => "k9k-fixtures",
          "currentRevision" => "2",
          "revisions" => [
            { "kind" => "ReplicaSet", "name" => "web-rev2", "uid" => "uid-rs-2", "revision" => "2", "status" => "Active", "active" => true, "rollbackEligible" => false },
            { "kind" => "ReplicaSet", "name" => "web-rev1", "uid" => "uid-rs-1", "revision" => "1", "status" => "Inactive", "active" => false, "rollbackEligible" => true },
          ],
          "truncated" => false,
        })
      end
    elsif resource == "statefulsets"
      if active_context == "k9k-ns-scoped"
        forbidden(id, "get", "statefulsets", group: "apps", namespace: ns, scope: "namespace")
      elsif mode == "sts_rollout_forbidden"
        forbidden(id, "list", "controllerrevisions", group: "apps", namespace: ns, scope: "namespace")
      elsif ns != "k9k-fixtures" || name != "database" || expected_uid != "uid-sts-database"
        respond_error(id, "identity_mismatch", "manifest identity no longer matches the selected resource")
      elsif mode == "sts_rollout_empty"
        respond(id, {
          "workloadKind" => "StatefulSet",
          "workloadName" => "database",
          "namespace" => "k9k-fixtures",
          "currentRevision" => "database-5f9c6d7b8c",
          "updatedRevision" => "database-5f9c6d7b8c",
          "revisions" => [],
          "truncated" => false,
        })
      elsif mode == "sts_rollout_rollback_eligible"
        respond(id, {
          "workloadKind" => "StatefulSet",
          "workloadName" => "database",
          "namespace" => "k9k-fixtures",
          "currentRevision" => "database-5f9c6d7b8c",
          "updatedRevision" => "database-5f9c6d7b8c",
          "revisions" => [
            { "kind" => "ControllerRevision", "name" => "database-5f9c6d7b8c", "uid" => "uid-cr-1", "revision" => "1", "status" => "Current", "active" => true, "rollbackEligible" => true },
          ],
          "truncated" => false,
        })
      else
        respond(id, {
          "workloadKind" => "StatefulSet",
          "workloadName" => "database",
          "namespace" => "k9k-fixtures",
          "currentRevision" => "database-5f9c6d7b8c",
          "updatedRevision" => "database-5f9c6d7b8c",
          "revisions" => [
            { "kind" => "ControllerRevision", "name" => "database-5f9c6d7b8c", "uid" => "uid-cr-1", "revision" => "1", "status" => "Current", "active" => true, "rollbackEligible" => false },
          ],
          "truncated" => false,
        })
      end
    else
      respond_error(id, "kubernetes_error", "unexpected rollout.history resource #{resource}")
    end
  when "rbac.check"
    verb = params["verb"].to_s
    sub = params["subresource"].to_s
    if verb == "update"
      respond(id, { "allowed" => false, "denied" => false, "reason" => "not permitted by Role" })
    elsif verb == "get" && sub == "log"
      respond(id, { "allowed" => true, "denied" => false })
    else
      respond(id, { "allowed" => false, "denied" => false })
    end
  when "rbac.effective"
    subject_kind = params["subjectKind"].to_s.strip
    subject_name = params["subjectName"].to_s.strip
    subject_ns = params["subjectNamespace"].to_s.strip
    binding_ns = params["bindingNamespace"].to_s.strip
    if subject_name.empty?
      respond_error(id, "invalid_params", "subjectName is required")
      next
    end
    if subject_kind == "ServiceAccount"
      if subject_ns.empty?
        if mode == "rbac_effective_accept_invalid"
          respond(id, {
            "subject" => { "kind" => subject_kind, "name" => subject_name },
            "bindings" => [],
            "warnings" => ["Static RBAC explanation only: it is not an authorization decision."],
            "truncated" => false,
          })
          next
        end
        respond_error(id, "invalid_params", "subjectNamespace is required for ServiceAccount")
        next
      end
      if !binding_ns.empty? && binding_ns != subject_ns
        respond_error(id, "invalid_params", "bindingNamespace must match the ServiceAccount namespace")
        next
      end
    elsif %w[User Group].include?(subject_kind)
      unless subject_ns.empty?
        respond_error(id, "invalid_params", "subjectNamespace is valid only for ServiceAccount")
        next
      end
    else
      respond_error(id, "invalid_params", "subjectKind must be User, Group, or ServiceAccount")
      next
    end

    warnings = [
      "Static RBAC explanation only: it is not an authorization decision. Use Check Access for the active kubeconfig identity.",
      "External authorizers, admission policy, and User/Group membership are not evaluated.",
    ]

    if active_context != "kind-k9k-test"
      unless mode == "rbac_effective_degraded_missing_warning"
        warnings << "Permission denied listing RoleBindings in namespace \"#{subject_ns}\" (missing list rbac.authorization.k8s.io/v1/rolebindings in namespace \"#{subject_ns}\"): forbidden. Namespaced grants may be missing."
        warnings << "Permission denied listing ClusterRoleBindings (missing list rbac.authorization.k8s.io/v1/clusterrolebindings at cluster scope): forbidden. Cluster-wide grants may be missing."
      end
      respond(id, {
        "subject" => { "kind" => subject_kind, "name" => subject_name, "namespace" => subject_ns },
        "bindings" => [],
        "warnings" => warnings,
        "truncated" => false,
      })
    else
      if mode == "rbac_effective_leak_endpoint" && !endpoints_from_kc.empty?
        warnings << "synthetic leaked endpoint=#{endpoints_from_kc.first}"
      end
      if mode == "rbac_effective_list_warning"
        warnings << "Permission denied listing RoleBindings in namespace \"#{subject_ns}\" (missing list rbac.authorization.k8s.io/v1/rolebindings in namespace \"#{subject_ns}\"): forbidden. Namespaced grants may be missing."
      end
      bindings = if mode == "rbac_effective_missing_binding" || subject_name != "fixture-reader" || subject_ns != "k9k-fixtures"
        []
      elsif mode == "rbac_effective_unresolved"
        [{
          "kind" => "RoleBinding",
          "name" => "fixture-reader-can-read-config",
          "namespace" => "k9k-fixtures",
          "roleKind" => "Role",
          "roleName" => "config-reader",
          "rules" => [],
          "roleResolved" => false,
          "warning" => "Could not read referenced Role: forbidden",
        }]
      else
        [{
          "kind" => "RoleBinding",
          "name" => "fixture-reader-can-read-config",
          "namespace" => "k9k-fixtures",
          "roleKind" => "Role",
          "roleName" => "config-reader",
          "rules" => [{
            "apiGroups" => [""],
            "resources" => ["configmaps"],
            "verbs" => %w[get list watch],
            "resourceNames" => [],
            "nonResourceURLs" => [],
          }],
          "roleResolved" => true,
        }]
      end
      respond(id, {
        "subject" => { "kind" => subject_kind, "name" => subject_name, "namespace" => subject_ns },
        "bindings" => bindings,
        "warnings" => warnings,
        "truncated" => false,
      })
    end
  else
    respond_error(id, "unknown_operation", "unsupported #{op}")
  end
end
RUBY
chmod +x "$fake_core"

# Reject symlinked K9K_CORE_PATH
ln -s "$fake_core" "$scratch/sym-k9k-core"
assert_rejected "kind-smoke rejects symlinked K9K_CORE_PATH" "symlink" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$scratch/sym-k9k-core" "$root/Scripts/kind-smoke.sh"

# Happy path: all 8 scenarios pass sequentially with ZERO secret output!
assert_ok "kind-smoke full 8-scenario offline run (normal)" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 "$root/Scripts/kind-smoke.sh"

for idx in 1 2 3 4 5 6 7 8; do
  if ! grep -Fq "[$idx/8] PASS:" "$scratch/last.out"; then
    echo "Missing scenario $idx pass line in kind-smoke output:" >&2
    cat "$scratch/last.out" >&2
    exit 1
  fi
done
grep -Fq "Disposable Kind smoke suite passed (8/8 scenarios)." "$scratch/last.out"
grep -Fq "Deployment & StatefulSet rollout history" "$scratch/last.out"
grep -Fq "verified rbac.effective" "$scratch/last.out"

# Verify ZERO canary secrets or decoy credentials appear anywhere in stdout or stderr!
for secret in \
  "$CANARY_CA" \
  "$CANARY_CERT" \
  "$CANARY_KEY" \
  "$CANARY_TOK_NS" \
  "$CANARY_TOK_LOGS" \
  "$CANARY_TOK_ROLLOUT" \
  "k9k-decoy-canary-token-do-not-read" \
  "198.51.100.99"
do
  if grep -Fq "$secret" "$scratch/last.out" || grep -Fq "$secret" "$scratch/last.err"; then
    fail_test "Secret canary leaked into kind-smoke.sh output!"
  fi
done
passed=$((passed + 1))

# Negative smoke driver checks: timeout, request-id mismatch, secret-leak detection, broken read-only guard.
assert_rejected "kind-smoke enforces per-request timeout" "Timed out" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=1 FAKE_CORE_MODE=stall "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke enforces strict request-id matching" "Protocol mismatch" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=mismatch_id "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke detects secret leakage and redacts output" "Secret leakage detected" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=leak_secret "$root/Scripts/kind-smoke.sh"
if grep -Fq "$CANARY_TOK_NS" "$scratch/last.out" || grep -Fq "$CANARY_TOK_NS" "$scratch/last.err"; then
  fail_test "Leaked canary secret was printed in error output!"
fi
passed=$((passed + 1))

assert_rejected "kind-smoke fails if read-only guard permits mutation" "expected structured error" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=allow_delete "$root/Scripts/kind-smoke.sh"

# Negative smoke driver checks for StatefulSet ControllerRevision history and rbac.effective.
assert_rejected "kind-smoke fails if StatefulSet ControllerRevision history is forbidden" "rollout\.history failed unexpectedly" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=sts_rollout_forbidden "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if StatefulSet rollout.history returns zero revisions" "expected >= 1 ControllerRevision" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=sts_rollout_empty "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if StatefulSet ControllerRevision is marked rollbackEligible" "non-rollback-eligible ControllerRevision" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=sts_rollout_rollback_eligible "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if least-privilege rbac.effective omits RoleBindings warning" "RoleBindings list-denied warning" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_degraded_missing_warning "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if admin rbac.effective omits fixture-reader binding" "expected at least one RBAC binding" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_missing_binding "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if admin rbac.effective leaves Role/config-reader unresolved" "expected roleResolved=true" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_unresolved "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if admin rbac.effective reports binding list warning" "unexpected binding list permission warning" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_list_warning "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke fails if rbac.effective accepts ServiceAccount without subjectNamespace" "expected structured error" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_accept_invalid "$root/Scripts/kind-smoke.sh"

assert_rejected "kind-smoke detects endpoint leakage in rbac.effective and redacts output" "Cluster endpoint leakage detected" \
  env K9K_KIND_DIR="$valid_dir" K9K_CORE_PATH="$fake_core" K9K_SMOKE_TIMEOUT=5 FAKE_CORE_MODE=rbac_effective_leak_endpoint "$root/Scripts/kind-smoke.sh"
if grep -Fq "https://127.0.0.1:54321" "$scratch/last.out" || grep -Fq "https://127.0.0.1:54321" "$scratch/last.err"; then
  fail_test "Leaked cluster endpoint canary was printed in rbac.effective error output!"
fi
passed=$((passed + 1))

assert_rejected "kind-smoke rejects invalid K9K_SMOKE_TIMEOUT" "positive integer" \
  env K9K_KIND_DIR="$valid_dir" K9K_SMOKE_TIMEOUT="abc" "$root/Scripts/kind-smoke.sh" --dry-run

real_acct_home=$(ruby "$root/Scripts/lib/path-guard.rb" real-home)
mkdir -p "$scratch/override-home"
assert_rejected "kind-up rejects real-account ~/.kube even when HOME is overridden" "HOME/\.kube" \
  env HOME="$scratch/override-home" K9K_KIND_DIR="$real_acct_home/.kube/k9k-test" "$root/Scripts/kind-up.sh" --dry-run

assert_sentinel_untouched "final offline verification"
echo "Offline disposable Kind tooling harness passed ($passed checks, zero real cluster/CLI calls)."
