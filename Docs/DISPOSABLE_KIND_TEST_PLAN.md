# Safe Disposable Kind Test Plan

This plan defines the isolated, zero-user-config validation workflow for K9k against a local disposable Kind cluster.

> [!IMPORTANT]
> **Hard isolation & pre-flight safety guards (`Scripts/kind-guard.rb` & `Scripts/kind-env.sh`)**:
> Every `Scripts/kind-*.sh` script runs offline safety checks **before any mutation, `kind`/`kubectl`/`k9k-core` execution, or network call**:
> - **Never reads, writes, merges, or switches `$HOME/.kube/config`.**
> - **Symlink, hardlink & path-aliasing rejection**: rejects any symlink path component (including `symlink/..` traversal) in `K9K_KIND_DIR`, `K9K_KIND_KUBECONFIG`, `K9K_KIND_PERSONAS_KUBECONFIG`, `kind.yaml`, fixture manifests, or `k9k-core`; rejects hardlinked kubeconfig files (`nlink > 1`); rejects `..`/canonical path aliasing into `$HOME/.kube`, external `$KUBECONFIG` entries, system directories, or tracked repository directories outside `.local/`.
> - **Proxy & client-override rejection**: rejects `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` (upper/lower case), `cluster.proxy-url`/`proxyURL`, `KUBERNETES_MASTER`, `KUBERNETES_SERVICE_*`, `KUBECTL_*`, and non-`unix://` `DOCKER_HOST`.
> - **Strict loopback disposable fixture only**: validates `kind.yaml` (`kind: Cluster`, matching `k9k-[a-z0-9-]+` name, loopback `apiServerAddress` if set) and validates kubeconfigs as single-document YAML without aliases or duplicate keys, pointing strictly to explicit `https://127.0.0.1:<port>` or `https://[::1]:<port>` with inline `certificate-authority-data`.
> - **No `exec` or external credential auth**: rejects `exec`, `auth-provider`/`authProvider`, `impersonate*`, `tokenFile`/`token-file`, `client-certificate`/`client-key` file paths, `certificate-authority` file paths, `insecure-skip-tls-verify: true`, and basic `username`/`password` auth.
> - **Exact non-ambiguous contexts**: `admin` kubeconfigs must contain only `kind-<cluster>`; `personas` kubeconfigs must contain the exact 5 disposable contexts (`kind-<cluster>`, `k9k-ns-scoped`, `k9k-logs-denied`, `k9k-rollout-readonly`, `k9k-broken-ref`).
> - **No existing cluster reuse**: `Scripts/kind-up.sh` refuses to overwrite existing isolated kubeconfigs or reuse an already-running Kind cluster — run `Scripts/kind-down.sh` first to recreate cleanly.
> - **Isolated app/helper sessions**: always launch `K9k.app` and `k9k-core` under a fresh temporary `HOME` and explicit `KUBECONFIG`.

## 1. Prerequisites

- Docker / local container runtime running over a local socket (for Kind)
- `kind`, `kubectl`, `ruby` (macOS system Ruby stdlib), `go`, and Xcode 26+ installed (`mise install`)
- Coordinator slot granted before running heavy native builds (`Scripts/build-core.sh && Scripts/build-app.sh` with `K9K_GO_JOBS=2 K9K_XCODE_JOBS=2`)

## 2. Offline Dry-Run & Guard Verification (Zero Cluster / Zero Tool Calls)

Verify all script syntax, fixture YAML validity, offline negative safety guards, and the full 8-scenario smoke driver against a synthetic offline stub before starting any container:

```sh
Scripts/kind-tooling-test.sh
Scripts/check-tooling.sh
Scripts/kind-up.sh --dry-run
Scripts/kind-seed.sh --dry-run
Scripts/kind-smoke.sh --dry-run
Scripts/kind-down.sh --dry-run
```

## 3. Create & Seed Fresh Disposable Cluster

```sh
Scripts/kind-up.sh
Scripts/kind-seed.sh
```

What `Scripts/kind-up.sh` does:

1. Validates paths, environment overrides, and `TestCluster/kind.yaml` offline.
2. Refuses to proceed if isolated kubeconfig files already exist or if `kind get clusters` already lists `$K9K_KIND_CLUSTER` (never reuses an existing cluster).
3. Creates the disposable Kind cluster with `env -u KUBECONFIG` writing strictly to `.local/kind-test/kubeconfig.yaml` (`0600`), then immediately validates the emitted kubeconfig with `kind-guard.rb`.

What `Scripts/kind-seed.sh` creates strictly inside `--kubeconfig .local/kind-test/kubeconfig.yaml --context kind-k9k-test` (after validating the admin kubeconfig and non-symlink manifests):

1. Applies `TestCluster/fixtures.yaml` (namespace `k9k-fixtures`, `ConfigMap`, placeholder `Secret`, `Deployment/web`, `Service/web`, `Ingress/web`, `StatefulSet/database`, `DaemonSet/node-agent`, `Job/completed-job`, `CronJob/heartbeat`, and CRD `widgets.k9k.example.com`).
2. Waits for `crd/widgets.k9k.example.com` `condition=Established` before applying `TestCluster/fixtures-custom-resources.yaml` (`Widget/sample-widget`), avoiding CRD discovery races.
3. Applies `TestCluster/fixtures-rbac.yaml` to create least-privilege ServiceAccounts and RoleBindings inside `k9k-fixtures`.
4. Rolls `Deployment/web` to revision 2 so Rollout History contains both an active and an inactive rollback-candidate ReplicaSet.
5. Mints short-lived 2h tokens via `kubectl create token`, builds `.local/kind-test/kubeconfig-personas.yaml` (`0600`) atomically via a private temp file without printing tokens, and validates the final file with `kind-guard.rb kubeconfig personas`.

### Persona RBAC Matrix

| Context | Default Namespace | Allowed | Intentionally Denied (403 / Diagnostic) |
| --- | --- | --- | --- |
| `kind-k9k-test` | `k9k-fixtures` | Full disposable cluster admin | Read-only mode blocks mutations locally |
| `k9k-ns-scoped` | `k9k-fixtures` | `list` pods, deployments, services, configmaps in `k9k-fixtures` | Cluster `list namespaces`, cluster-wide `list pods`, `watch pods`, `get pods`, `list events`, `get pods/log`, `get deployments` / `list replicasets` |
| `k9k-logs-denied` | `k9k-fixtures` | `get/list/watch` pods, deployments, replicasets, controllerrevisions, events in `k9k-fixtures` | Cluster `list namespaces`, `get pods/log`, all mutations |
| `k9k-rollout-readonly` | `k9k-fixtures` | `get/list/watch` pods, `pods/log`, events, deployments, replicasets in `k9k-fixtures` | Cluster `list namespaces`, `update/patch/delete` deployments |
| `k9k-broken-ref` | `k9k-fixtures` | None (synthetic broken context) | Missing `cluster` and `user` kubeconfig references |

## 4. Automated Sequential Helper Smoke (All 8 Scenarios)

Build `k9k-core` first when granted a build slot (`Scripts/build-core.sh`); `Scripts/kind-smoke.sh` never triggers hidden native builds. Then run:

```sh
Scripts/kind-smoke.sh
```

`Scripts/kind-smoke.sh` validates `.local/kind-test/kubeconfig-personas.yaml` with `kind-guard.rb`, prepares a fresh isolated temporary `HOME` containing a synthetic decoy `~/.kube/config` (and malformed `invalid.yaml`), and drives `k9k-core serve` via `Scripts/kind-smoke-driver.rb` using strict sequential request/response handling, monotonic `id` matching, per-request/stream timeouts (`K9K_SMOKE_TIMEOUT`, default `20`s), and zero secret output (asserting no kubeconfig tokens, certs, keys, or decoy credentials appear in responses or logs):

1. **First-run missing kubeconfig**: `health.ping` succeeds; `kubeconfig.status` reports `state: "missing"` (`contextCount: 0`) without falling back to the decoy `$HOME/.kube/config`; `context.list` is empty (`[]`).
2. **Malformed YAML kubeconfig**: `kubeconfig.reload` to `invalid.yaml` reports `state: "invalid"` (`contextCount: 0`) with non-empty diagnostics.
3. **Read-Only mode & personas reload**: `policy.readOnly` (`enabled: true`) succeeds; `kubeconfig.reload` to `kubeconfig-personas.yaml` reports `state: "ready"`, `activeContext: "kind-k9k-test"`, `contextCount: 5`, and `context.list` returns the exact 5 disposable contexts with zero secret/endpoint leakage.
4. **Broken context diagnostics (`k9k-broken-ref`)**: `context.inspect` reports missing `cluster` (`missing-cluster`) and `authInfo` (`missing-user`) references with `cluster_reference_missing` and `auth_reference_missing` diagnostics and zero endpoint/credential leakage.
5. **Namespace-scoped least-privilege recovery (`k9k-ns-scoped`)**: `context.select` succeeds in Read-Only mode; `namespace.list` and cluster-wide `v1/pods` return structured `forbidden`; `k9k-fixtures` `v1/pods` and `apps/v1/deployments` list cleanly (capturing live `web-*` Pod and `Deployment/web` UIDs); inspector `resource.get`, `resource.events`, `logs.open` (`pods/log`), and `rollout.history` all return structured `forbidden` errors.
6. **Inspector success & logs recovery (`k9k-logs-denied`)**: `context.select` succeeds; inspector `resource.get` (`web-*` Pod) returns full metadata and `spec.containers`; `resource.events` succeeds; `rollout.history` on `Deployment/web` returns `>= 2` revisions (active + inactive rollback-eligible); `logs.open` returns structured `forbidden` for `get` `pods/log`.
7. **Actual pod logs & rollout rollback RBAC denial (`k9k-rollout-readonly`)**: `context.select` succeeds; `logs.open` streams actual `web-*` container `logs.data` (`>= 1` non-empty line, zero `logs.error`) and finishes with `logs.closed` (`reason: "completed"`); `rollout.history` returns `>= 2` revisions; `rbac.check` confirms `update` on `apps/v1/deployments` (`web`) is denied (`allowed: false`) while `get` on `v1/pods` subresource `log` is allowed (`allowed: true`).
8. **Admin discovery, CRD listing & Read-Only guards (`kind-k9k-test`)**: `context.select` succeeds; `namespace.list` includes `k9k-fixtures`; `discovery.list` includes `k9k.example.com/widgets`; `resource.listPage` lists `Widget/sample-widget`; explicit Read-Only guards reject `resource.delete`, `context.update`, and `deployment.rollback` with `error.code == "read_only"` strictly targeting **nonexistent sentinel names** (never real fixtures).

## 5. Manual Native macOS GUI Checklist

Launch the built Debug app inside a fresh isolated `HOME` with explicit disposable-only isolation:

```sh
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-gui-home.XXXXXX")
mkdir -p "$iso/.config"

# First-run onboarding check (no initial kubeconfig):
HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  open -W -n DerivedData/Build/Products/Debug/K9k.app --args --disposable-only --read-only

# Or launch directly against the disposable personas kubeconfig:
# HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
#   open -W -n DerivedData/Build/Products/Debug/K9k.app \
#   --args --disposable-only --read-only --kubeconfig "$PWD/.local/kind-test/kubeconfig-personas.yaml"
```

Verify each workflow:

1. **First-run missing kubeconfig**:
   - Sidebar shows `No Cluster` / `Setup Required` and the **Disposable Session** badge (never `Connecting…` + `Connected`, and **Use Default Kubeconfig** is hidden).
   - Workspace renders `OnboardingRecoveryView` with zero fallback to `~/.kube/config`.
   - Press `⇧⌘O` or click **Choose Kubeconfig…** and select `.local/kind-test/kubeconfig-personas.yaml`.
2. **Invalid context recovery (`⇧⌘C` Manage Contexts)**:
   - Press `⇧⌘C` (**Manage Contexts…**), inspect `k9k-broken-ref` (or edit a temp copy inside `$iso/` to set `current-context: k9k-broken-ref`), and verify diagnostics show missing cluster/user reference names without endpoints/tokens while sibling contexts remain one-click selectable.
3. **Read-only context switching & namespace-scoped 403 recovery**:
   - Enable **Read-only Mode** in toolbar Actions / Settings.
   - Switch to `k9k-ns-scoped` — switching succeeds while Read-only remains active.
   - Inline banner explains cluster `list namespaces` was denied; K9k automatically scopes to `k9k-fixtures` and lists `web-*` Pods; inline banner notes `watch` permission denied.
   - Switch namespace picker to `All Namespaces` -> inline `Permission Denied for Pod` view offers **Use Namespace “k9k-fixtures”**, **Enter Namespace…**, **Check Access…**, and **Retry**.
   - Recover with one click back to `k9k-fixtures` (and test **Namespace → Enter Namespace…**).
4. **Inspector recovery (`k9k-ns-scoped`)**:
   - Click a `web-*` Pod -> Overview shows inline **Full Object Read Denied** (`get` pods) with **Check Access…** and **Retry Details** (no modal popup).
   - Switch to **Events** tab -> shows **Events Access Denied** (never falsely says "No Events"), pauses polling, and **Check Access…** pre-fills `list v1/events` in `k9k-fixtures`.
   - Switch to **Raw JSON** and **Metadata** tabs -> show clear inline recovery instead of empty placeholders.
5. **Logs recovery (`k9k-logs-denied` vs `k9k-rollout-readonly`)**:
   - Switch to `k9k-logs-denied`, open **View Logs** on a `web-*` Pod -> inline **Pod Logs Access Denied** inside the log sheet with **Check Access…** pre-filled for `get v1/pods` subresource `log`.
   - Switch to `k9k-rollout-readonly`, open **View Logs** -> toggle **Previous** (triggers **View Current Container Logs** recovery), then confirm live nginx logs stream cleanly.
6. **Rollout history & rollback recovery (`k9k-ns-scoped` → `k9k-rollout-readonly` → `kind-k9k-test`)**:
   - On `k9k-ns-scoped`, inspect `Deployment/web` -> **Load Revision History** shows inline `apps/v1` permission denial with **Check Access…**.
   - On `k9k-rollout-readonly`, **Load Revision History** loads revision 2 (Active) and revision 1 (Inactive). Open revision 1 -> shows Read-only Mode notice; temporarily disable Read-only -> click **Roll Back…** and confirm the rollback confirmation dialog -> shows inline **Rollback Permission Denied** (`update` on `apps/v1/deployments`) with **Check Update Access…** and **Close**.
   - Verify switching between `Deployment/web` and `StatefulSet/database` resets revision history cleanly with no stale rows.

## 6. Teardown

Remove your temporary isolated `HOME` directory when finished. If you created and own the disposable `k9k-test` cluster for this validation run and no longer need it, retire the cluster and isolated kubeconfig state with `Scripts/kind-down.sh`:

```sh
rm -rf "$iso"
# Run only when retiring a disposable cluster you created/own:
Scripts/kind-down.sh
```

Verify host config was untouched: `$HOME/.kube/config` modification timestamp and current context remain unchanged.
