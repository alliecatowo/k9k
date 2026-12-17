# Safe Disposable Kind Test Plan (Next Pass)

This plan defines the isolated, zero-user-config validation pass for K9k against a local disposable Kind cluster.

> [!IMPORTANT]
> **Hard isolation rules**:
> - Never read, write, merge, or switch `$HOME/.kube/config`.
> - All Kind scripts default to `.local/kind-test/` (gitignored) and refuse to execute if `K9K_KIND_KUBECONFIG` resolves inside `$HOME/.kube` or if the cluster name does not start with `k9k-`.
> - Always launch `K9k.app` and `k9k-core` under a fresh temporary `HOME` and explicit `KUBECONFIG`.

## 1. Prerequisites

- Docker / container runtime running locally (for Kind)
- `kind`, `kubectl`, `go`, and Xcode 26+ installed (`mise install`)
- Coordinator slot granted before running heavy `xcodebuild` (`Scripts/build-core.sh && Scripts/build-app.sh` with `K9K_GO_JOBS=2 K9K_XCODE_JOBS=2`)

## 2. Dry-Run Precheck (Zero Cluster Access)

Verify all script syntax, fixture YAML validity, and safety guards before starting any container:

```sh
Scripts/check-tooling.sh
Scripts/kind-up.sh --dry-run
Scripts/kind-seed.sh --dry-run
Scripts/kind-smoke.sh --dry-run
Scripts/kind-down.sh --dry-run
```

## 3. Create & Seed Disposable Cluster

```sh
Scripts/kind-up.sh
Scripts/kind-seed.sh
```

What `Scripts/kind-seed.sh` creates strictly inside `--kubeconfig .local/kind-test/kubeconfig.yaml --context kind-k9k-test`:

1. Applies `TestCluster/fixtures.yaml` (namespace `k9k-fixtures`, `ConfigMap`, placeholder `Secret`, `Deployment/web`, `Service/web`, `Ingress/web`, `StatefulSet/database`, `DaemonSet/node-agent`, `Job/completed-job`, `CronJob/heartbeat`, and CRD `widgets.k9k.example.com`).
2. Waits for `crd/widgets.k9k.example.com` `condition=Established` before applying `TestCluster/fixtures-custom-resources.yaml` (`Widget/sample-widget`), avoiding CRD discovery races.
3. Applies `TestCluster/fixtures-rbac.yaml` to create least-privilege ServiceAccounts and RoleBindings inside `k9k-fixtures`.
4. Rolls `Deployment/web` to revision 2 so Rollout History contains both an active and an inactive rollback-candidate ReplicaSet.
5. Mints short-lived 2h tokens via `kubectl create token` and writes an isolated multi-persona kubeconfig at `.local/kind-test/kubeconfig-personas.yaml` (`0600`).

### Persona RBAC Matrix

| Context | Default Namespace | Allowed | Intentionally Denied (403 / Diagnostic) |
| --- | --- | --- | --- |
| `kind-k9k-test` | `k9k-fixtures` | Full disposable cluster admin | Read-only mode blocks mutations locally |
| `k9k-ns-scoped` | `k9k-fixtures` | `list` pods, deployments, services, configmaps in `k9k-fixtures` | Cluster `list namespaces`, cluster-wide `list pods`, `watch pods`, `get pods`, `list events`, `get pods/log`, `list replicasets` |
| `k9k-logs-denied` | `k9k-fixtures` | `get/list/watch` pods, deployments, replicasets, controllerrevisions, events in `k9k-fixtures` | Cluster `list namespaces`, `get pods/log`, all mutations |
| `k9k-rollout-readonly` | `k9k-fixtures` | `get/list/watch` pods, `pods/log`, events, deployments, replicasets in `k9k-fixtures` | Cluster `list namespaces`, `update/patch/delete` deployments |
| `k9k-broken-ref` | `k9k-fixtures` | None (synthetic broken context) | Missing `cluster` and `user` kubeconfig references |

## 4. Automated Isolated Helper Smoke

```sh
Scripts/kind-smoke.sh
```

Verifies over NDJSON IPC with an isolated temporary `HOME`:

- Missing kubeconfig reports `kubeconfig.status` `state: "missing"` without falling back to `$HOME/.kube/config`.
- Malformed YAML kubeconfig reports `state: "invalid"`.
- `context.inspect` on `k9k-broken-ref` reports `cluster_reference_missing` and `auth_reference_missing` with zero credential leakage.
- `k9k-ns-scoped` in Read-Only mode selects context successfully, receives structured `forbidden` details for `namespace.list` and cluster-wide `pods`, and lists `k9k-fixtures` Pods cleanly.
- `kind-k9k-test` discovers `widgets.k9k.example.com` and blocks `resource.delete` when `policy.readOnly` is enabled.

## 5. Manual Native macOS GUI Checklist (Next Pass)

Launch the built Debug app inside a fresh isolated `HOME`:

```sh
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-gui-home.XXXXXX")
HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="$iso/missing.yaml" \
  open -W -n DerivedData/Build/Products/Debug/K9k.app
```

Verify each workflow:

1. **First-run missing kubeconfig**:
   - Sidebar shows `No Cluster` / `Setup Required` (never `Connecting…` + `Connected`).
   - Workspace renders `OnboardingRecoveryView` listing `$iso/missing.yaml` as missing.
   - Click **Choose Kubeconfig…** and select `.local/kind-test/kubeconfig-personas.yaml`.
2. **Invalid context recovery**:
   - Select `k9k-broken-ref` (or edit a temp copy to set `current-context: k9k-broken-ref`) and verify diagnostics show missing cluster/user reference names without endpoints/tokens, and sibling contexts are one-click selectable.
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
   - On `k9k-ns-scoped`, inspect `Deployment/web` -> **Load Revision History** shows inline `apps/v1/replicasets` permission denial with **Check Access…**.
   - On `k9k-rollout-readonly`, **Load Revision History** loads revision 2 (Active) and revision 1 (Inactive). Open revision 1 -> shows Read-only Mode notice; temporarily disable Read-only -> click **Roll Back…** -> shows inline **Rollback Permission Denied** (`update` on `apps/v1/deployments`) with **Check Update Access…** and **Close**.
   - Verify switching between `Deployment/web` and `StatefulSet/database` resets revision history cleanly with no stale rows.

## 6. Teardown

Always destroy the disposable cluster and isolated kubeconfig state after validation:

```sh
Scripts/kind-down.sh
rm -rf "$iso"
```

Verify host config was untouched: `$HOME/.kube/config` modification timestamp and current context remain unchanged.
