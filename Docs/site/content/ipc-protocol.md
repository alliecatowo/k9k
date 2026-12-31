+++
title = "Helper IPC protocol"
weight = 60
+++

`K9k.app` starts `Contents/Resources/k9k-core` as its child process. The app communicates on stdin/stdout with one UTF-8 JSON object per line. Stderr is reserved for diagnostics (sanitized before emission) and never parsed as protocol data.

## Transport and envelope

Every request and envelope has `version: 1`. Requests contain a caller-generated `id`, operation name, optional `streamID`, and structured `params`. Responses echo `id` with `type: "response"`; asynchronous events echo `streamID`. Errors use a stable `code`, human-readable `message`, and optional structured `details`.

## Canonical v1 operations (58)

Defined as typed constants in `Backend/internal/protocol/operations.go`:

`health.ping`, `policy.readOnly`, `kubeconfig.status`, `kubeconfig.reload`, `config.summary`, `config.document`, `config.write`, `context.list`, `context.inspect`, `context.select`, `context.update`, `context.rename`, `context.copy`, `context.delete`, `namespace.list`, `discovery.list`, `resource.list`, `resource.listPage`, `resource.get`, `resource.patch`, `resource.scale`, `resource.delete`, `resource.events`, `resource.watch`, `events.watch`, `metrics.list`, `relationships.get`, `rollout.history`, `deployment.rollback`, `cronjob.trigger`, `node.drain`, `node.shell.resolve`, `pod.debug`, `rbac.check`, `rbac.effective`, `manifest.get`, `manifest.diff`, `manifest.diffImported`, `manifest.apply`, `manifest.applyBatch`, `manifest.applyMixed`, `manifest.deleteBatch`, `helm.history`, `helm.inspect`, `helm.repository.inspect`, `helm.rollback`, `helm.uninstall`, `helm.upgrade.plan`, `helm.upgrade`, `logs.open`, `exec.open`, `attach.open`, `exec.stdin`, `exec.stdin.close`, `exec.resize`, `portforward.open`, `portforward.resolveService`, and `stream.cancel`.

Compatibility aliases `health` and `ping` map to `health.ping` for CLI/smoke tooling; unused aliases `resource.cancel` and `resource.watch.cancel` were removed in Wave 2.

## Asynchronous stream events (23)

Defined in `Backend/internal/protocol/operations.go`:

- **Resource watch**: `resource.watch.started`, `resource.added`, `resource.modified`, `resource.deleted`, `resource.watch.bookmark`, `resource.watch.event`, `resource.watch.error`, `resource.watch.closed`
- **Events watch**: `events.watch.started`, `events.watch.event`, `events.watch.error`, `events.watch.closed`
- **Logs**: `logs.data`, `logs.error`, `logs.closed`
- **Exec & Attach**: `exec.started`, `exec.stdout`, `exec.stderr`, `exec.error`, `exec.closed`
- **Port-forward**: `portforward.ready`, `portforward.error`, `portforward.closed`

Long-lived `resource.watch`, `events.watch`, `logs.open`, `exec.open`, `attach.open`, and `portforward.open` streams share one helper-process budget of 64 active stream IDs. A duplicate ID returns `stream_exists`; a full budget returns `stream_limit` with `{"limit": 64}` details and cancels the rejected context. `stream.cancel`, normal completion, and helper shutdown immediately release a slot.

## Wire error codes (23) and structured detail categories (12)

| Error code | Meaning / `details` shape |
| --- | --- |
| `parse_error` | Malformed NDJSON line |
| `unsupported_version` | Request `version != 1`; attaches `{"supported": 1}` |
| `invalid_request` | Missing/invalid envelope fields (`id`, `operation`, etc.) |
| `unknown_operation` | Unrecognized operation name |
| `invalid_params` | Invalid or missing operation parameters |
| `confirmation_required` | Mutating action missing `confirm: true` |
| `read_only` | Blocked while `policy.readOnly` is enabled |
| `config_error` | Local K9s config directory/file validation, read, or write failure |
| `context_switching` | Concurrent request attempted during context switch or kubeconfig reload barrier |
| `context_switched` | In-flight operation or stream cancelled due to context switch or reload |
| `forbidden` | Helper-side policy or RBAC denial (attaches structured `details` where available) |
| `kubernetes_error` | Kubernetes API or transport error with credential-free structured `details` |
| `metrics_unavailable` | `metrics.k8s.io/v1beta1` API unavailable in the active cluster |
| `identity_mismatch` | Live UID/resourceVersion/owner does not match expected precondition |
| `manifest_conflict` | Server-side apply ownership conflict |
| `manifest_validation_failed` | Manifest schema, dry-run, or admission failure |
| `stale_release` | Helm release changed, pending, uninstalling, or uninstalled since review |
| `stream_closed` | Input/resize sent to an already-closed stream |
| `stream_exists` | Duplicate active `streamID` |
| `stream_limit` | Active stream budget (64) exhausted; attaches `{"limit": 64}` |
| `stream_not_found` | `streamID` does not match an active stream |
| `input_backpressure` | Bounded `exec.stdin` queue is full |
| `marshal_error` | Server failed to serialize a response envelope |

Structured `details` carry credential-free fields: `category`, `statusCode`, `reason`, `verb`, `group`, `version`, `resource`, `subresource`, `namespace`, `name`, `scope`, and `retryable`.

The 12 `ErrorDetails.Category` values are: `bad_request`, `conflict`, `context_invalid`, `context_not_selected`, `forbidden`, `kubeconfig_invalid`, `kubeconfig_missing`, `kubernetes_error`, `not_found`, `unauthorized`, `unavailable`, and `unreachable`.

Error text is redacted before it leaves the helper: `error.message`, recursively sanitized `details` strings, stream error messages, config errors, relationship warnings, and `node.drain` failure reasons replace private keys (including encrypted/truncated PEM headers), bearer/basic/digest/cookie headers, JWT/JWE tokens, URL credentials, and `key=value`/JSON secrets with `[REDACTED]`, and shorten home directories (including `/System/Volumes/Data/Users/...` APFS firmlinks) to `~`. TLS verification failures report `category: "unreachable"`, `reason: "TLSError"`, `retryable: false`.

## Health, policy, kubeconfig, and K9s config

- **`health.ping`**: No parameters. Returns `{ "status": "ok", "protocolVersion": 1 }`. Used by CLI/packaging/CI smoke checks.
- **`policy.readOnly`**: Takes `{ "enabled": bool }`, executes synchronously in `readRequests`, and returns effective `{ "enabled" }`. Entering read-only mode cancels active `exec`/`attach`/`portforward` streams and blocks config/context writes (`context.update`, `context.rename`, `context.copy`, `context.delete`, `config.write`), Kubernetes mutations, `helm.upgrade.plan`, and `exec.open`/`exec.stdin`/`exec.stdin.close`/`exec.resize`/`attach.open`/`portforward.open` with `read_only` before contacting Kubernetes. Read-only inspection, listing, watching, logs, rollout history, `kubeconfig.status`, `kubeconfig.reload`, `context.inspect`, in-memory `context.select`, `stream.cancel`, and disabling read-only mode remain available.
- **`kubeconfig.status`**: Read-only and credential-free. Returns `{ state, source, paths, currentContext?, activeContext?, contextCount, diagnostics, error? }` where `state` is `ready | missing | invalid | empty | no_current_context | invalid_current_context` and `source` is `env | explicit | disposable | default | memory`. Each `paths` item reports `{ path, exists, readable }` (no credentials); each `diagnostics` item reports `{ code, message, severity, path? }`. Under `K9K_DISPOSABLE_ONLY=1`, fallback to `~/.kube/config` is blocked and paths inside `~/.kube` (including APFS firmlinks and case variants), proxies (`restConfig.Proxy` forced nil), `exec`/`auth-provider` plugins, and non-loopback endpoints are rejected.
- **`kubeconfig.reload`**: Accepts `{ path }` (strictly bound without `~/.kube/config` fallback) or `{ useDefault: true }` (blocked under `K9K_DISPOSABLE_ONLY=1`), cancels and fences active streams under the context-switch barrier, reloads clients atomically, and returns updated `kubeconfig.status`.
- **`config.summary`**: Optional `{ directory }` (defaults to `K9S_CONFIG_DIR`, `XDG_CONFIG_HOME/k9s`, then `~/.config/k9s`). Returns sorted `aliases`, `hotkeys`, `plugins` (including `<dir>/plugins/*.yaml` with `inputs`, `overwriteOutput`, `pipes`), `views`, and `jumps`, plus `files` map `{ path, exists, error? }`. Under `K9K_DISPOSABLE_ONLY=1`, refuses directories resolving inside real-account `~/.kube` or ordinary host config. Never executes plugins.
- **`config.document`**: Takes `{ name, directory? }` and returns `{ name, path, exists, sha256, content }` for one bounded (1 MiB) regular K9s YAML file.
- **`config.write`**: Takes `{ name, directory?, expectedSHA256, content, confirm: true }`. Serialized with per-path mutex + advisory `flock`, validates YAML/schema, verifies SHA-256 under lock, calls `Sync()` before atomic rename, and returns updated metadata. Blocked in read-only mode.

## Contexts, namespaces, and discovery

- **`context.list`**: No parameters. Returns array of `{ name, cluster, user, namespace?, current }` without endpoints or credentials.
- **`context.inspect`**: Read-only; optional `{ name }` (defaults to active context). Returns cluster and AuthInfo **names**, existence booleans, sorted `usedBy` context names, and structural diagnostics. Never returns server URLs, TLS material, or credentials.
- **`context.select`**: Takes `{ name }`. Atomically constructs candidate deferred config and all four Kubernetes clients before swapping; cancels and generation-fences every old stream. Returns `{ selected }`. Allowed in read-only mode.
- **`context.update`**: Requires `{ name, namespace, confirm: true }`. Updates only the context's default namespace via `clientcmd.ModifyConfig`.
- **`context.rename`**: Requires `{ source, newName, confirm: true }`. Renames a context key via `clientcmd.ModifyConfig` without exposing or modifying credentials.
- **`context.copy`**: Requires `{ source, newName, namespace, confirm: true }`. Copies cluster/AuthInfo references and default namespace to a new context key.
- **`context.delete`**: Requires `{ name, confirm: true }`. Deletes an inactive context entry (active context must be switched away from first).
- **`namespace.list`**: No parameters. Returns sorted accessible namespace names `[]string`.
- **`discovery.list`**: Optional `{ includeWarnings?: bool }`. By default returns preferred `[]ResourceType` (`group`, `version`, `resource`, `kind`, `namespaced`, `shortNames`, `verbs`). When `includeWarnings: true`, returns `{ resources: [...], warnings: [...] }` surfacing partial API group discovery failures instead of silently dropping them.

## Resources, watches, events, and rollouts

- **`resource.list`**: Unbounded compatibility list for a GVR (`gvr` or `group`/`version`/`resource`, `namespaced`, `namespace?`, `labelSelector?`, `fieldSelector?`). Returns `{ items }` containing raw objects. Prefer `resource.listPage` for UI browsing.
- **`resource.listPage`**: Bounded browser read path accepting `limit` (1–500, default 250), opaque `continue`, and at most 32 simple dot-path `columns`. Returns `{ items, resourceVersion, continue?, remainingItemCount? }` without full raw objects.
- **`resource.get`**: Takes `{ gvr | group/version/resource, namespaced, namespace?, name }`. Returns the full raw Kubernetes object.
- **`resource.patch`**: Takes `{ gvr | group/version/resource, namespaced, namespace?, name, patch, patchType?, expectedUID?, expectedResourceVersion?, confirm: true }`. Optional UID/resourceVersion preconditions return `identity_mismatch` on stale objects.
- **`resource.scale`**: Takes `{ gvr | group/version/resource, namespaced, namespace?, name, replicas, expectedUID?, expectedResourceVersion?, confirm: true }`. Validates bounds and optional preconditions.
- **`resource.delete`**: Takes `{ gvr | group/version/resource, namespaced, namespace?, name, expectedUID?, expectedResourceVersion?, confirm: true }`. Passes Kubernetes UID/resourceVersion preconditions when supplied.
- **`resource.watch`**: Takes GVR, scope, selectors, `resourceVersion`, optional `compact: true`, and at most 32 `columns` (validated with `validateProjectionPath`, matching `resource.listPage`). Emits `resource.watch.started`, incremental `resource.added`/`resource.modified`/`resource.deleted`, `resource.watch.bookmark`, fallback `resource.watch.event`, `resource.watch.error`, and `resource.watch.closed`.
- **`resource.events`**: Takes `{ namespace, uid? }`. Lists bounded Kubernetes Events related to the object/namespace.
- **`events.watch`**: Takes `{ streamID, namespace, uid? }`. Opens a cancellable live Event watch preferring `events.k8s.io/v1` with automatic `core/v1` fallback when `events.k8s.io/v1` is unavailable. Emits `events.watch.started`, normalized `events.watch.event`, `events.watch.error`, and `events.watch.closed`.
- **`rollout.history`**: Takes `{ group: "apps", version: "v1", resource: "deployments"|"statefulsets"|"daemonsets"|"replicasets", namespace, name, expectedUID }`. UID-verifies the workload, scans at most 500 revision objects, and returns up to 128 metadata-only entries (no historical PodTemplates). Deployment history returns owned ReplicaSets; StatefulSet/DaemonSet history returns read-only ControllerRevisions.
- **`deployment.rollback`**: Takes `{ namespace, replicaSet, expectedRSUID, confirm: true }`. Verifies ReplicaSet UID, inactive state, and `apps/v1` Deployment controller ownership before replacing the Deployment's full PodTemplateSpec via typed `Update`.

## Logs, exec, attach, port-forward, and cancellation

- **`logs.open`**: Requires `streamID`, `namespace`, and `pod`; optional `container`, `previous`, `follow`, `timestamps`, `tailLines` (default 500, 1–10,000), `sinceSeconds` (<= 31 days), `limitBytes` (default 8 MiB, max 16 MiB). Returns `{ "streamID", "status": "started" }`. Emits `logs.data` (`{ line }`), optional `logs.error` (`{ message }`), and exactly one `logs.closed` (`{ reason }`).
- **`exec.open`**: Requires `streamID`, `namespace`, `pod`, and non-empty `command` argv array (`<= 64` args, no NUL bytes, `<= 64 KiB` total); optional `container`, `tty` (default `true`), `stdin` (default `true` when `tty`, `false` otherwise), `initialColumns`/`initialRows` (default `80`×`24`). Emits `exec.started`, base64 `exec.stdout`/`exec.stderr` chunks, optional `exec.error` (with `message` and `exitCode`), and `exec.closed`.
- **`attach.open`**: Same transport and `exec.*` event lifecycle as `exec.open` against `pods/attach` (`attach: true`, no command argv).
- **`exec.stdin`**, **`exec.stdin.close`**, **`exec.resize`**: Ordered stdin frames (UTF-8 `data` or `dataBase64`, capped at 64 KiB, bounded queue returning `input_backpressure`), EOF half-close (`exec.stdin.close` drains queued chunks before emitting EOF), and TTY resize (`columns`, `rows`).
- **`portforward.open`**: Requires `streamID`, `namespace`, `pod`, and `remotePort` (1–65535); optional `localPort` (default `0`), `localAddress` (default `127.0.0.1`; `"localhost"` is normalized to `"127.0.0.1"`, non-loopback rejected). Returns `{ streamID, status: "ready", namespace, pod, localAddress, localPort, remotePort }` once ready, or `{ streamID, status: "cancelled" }` if cancelled before readiness. Emits `portforward.ready`, optional `portforward.error`, and `portforward.closed`.
- **`portforward.resolveService`**: Bounded backend Service-to-Pod target resolver avoiding unpaginated `resource.list`. Takes `{ namespace, name, servicePort? }` and returns one eligible non-terminating Pod plus resolved numeric `remotePort` (fails clearly on selector-less or unmatched Services).
- **`stream.cancel`**: Cancels the given `streamID` and releases its budget slot.

## Helm v3, manifests, relationships, RBAC, metrics, and node operations

- **`helm.history`**: Takes `{ namespace, release }` and returns `{ release, namespace, revisions, total, truncated }` (capped at 128 Secret-backed `owner=helm` revisions, newest first).
- **`helm.inspect`**: Takes `{ namespace, release, storageName, revision }`. Returns Chart.yaml metadata, `sensitiveContentAvailable`, and (only when both `includeSensitive: true` and `acknowledgeSensitive: true`) bounded `manifest`, `notes`, `valuesJSON`, and `sensitive.warning`. Decoded storage capped at 4 MiB; each sensitive field capped at 1 MiB.
- **`helm.repository.inspect`**: Offline inspection of user-selected `repositories.yaml` (1 MiB max); returns credential-free `http`/`https` `{ name, url }` entries with warnings for rejected URLs/query/fragments.
- **`helm.rollback`**, **`helm.uninstall`**, **`helm.upgrade.plan`**, **`helm.upgrade`**: Genuine Helm SDK actions against exact reviewed current storage (`expectedStorageName`, `expectedRevision`) with Secret-driver RBAC preflights, 45s per-API-call bounds, and `stale_release` protection. `helm.uninstall` fixes `KeepHistory: true` and requires exact `confirmationText == release`. `helm.upgrade.plan` returns bounded sensitive output plus `manifestDigest` / `planDigest` (length-prefixed, active-context-bound, constant-time verified on `helm.upgrade`); accepts local `.tgz` archives only (8 MiB compressed / 32 MiB extracted / 2,048 files / 4 MiB each, regular files only).
- **`relationships.get`**: Bounded read-only BFS graph (3 hops, 160/kind, 640 total, 48 resolutions, 96 nodes, 240 edges). Returns `rootID`, `nodes`, directed `edges`, `truncated`, `maxDepth`, and non-fatal `warnings`. The native XRay sheet keeps 20-second auto-refresh opt-in (`autoRefreshEnabled = false`).
- **`rbac.check`**: Non-mutating `SelfSubjectAccessReview` for the active identity (`verb`, `resource` or `gvr`, optional `group`/`version`/`subresource`/`namespace`/`name`). Returns `{ allowed, denied, reason, evaluationError }`.
- **`rbac.effective`**: Bounded static explanation for `User`, `Group`, or `{ ServiceAccount, subjectNamespace }` (512 binding scan cap, 128 role cap). Returns `{ subject, bindings, warnings, truncated }`. Never impersonates.
- **`manifest.get`**: Returns `{ identity, yaml }` with `status` and server-managed metadata removed.
- **`manifest.diff`** / **`manifest.diffImported`**: UID-pinned non-forced server-side-apply dry-run diff returning canonical live/preview documents, unified diff, and structured `{ path, operation, live, preview }` changes.
- **`manifest.apply`**: Updates an existing object with `expectedUID` or creates explicitly with `create: true` (no `expectedUID`). Dry-runs first; non-forced SSA.
- **`manifest.applyBatch`** / **`manifest.applyMixed`**: Bounded (100-document) file/directory import paths. Strict-parses and dry-runs every document before any confirmed, explicitly non-transactional apply. Confirmed `items` entries include **`created: bool`**; clients must restrict subsequent `manifest.deleteBatch` calls strictly to `created: true` identities so pre-existing objects updated by an import are never offered for deletion.
- **`manifest.deleteBatch`**: Deletes at most 100 concrete `{ group, version, resource, namespaced, namespace, name, uid, kind }` identities after full-batch delete SSAR and live UID preflight, passing Kubernetes UID preconditions on each delete.
- **`metrics.list`**: Direct `metrics.k8s.io/v1beta1` reads for `pods` or `nodes`. Returns `metrics_unavailable` when Metrics Server is absent.
- **`node.drain`**: Requires `{ node, ignoreDaemonSets: true, confirm: true }`, optional `deleteEmptyDirData: bool`, and optional **`force: bool`** (allows evicting standalone Pods with no controller owner — distinct from force-deletion; the Swift UI keeps `force: false`). Calls `policy/v1` evictions on a cordoned node and returns `{ evicted, skipped, blocked, failures }`.
- **`node.shell.resolve`**: Verifies one exact non-terminating Running Pod owned by the configured trusted DaemonSet on the target node before SSAR-gated `pods/exec`.
- **`cronjob.trigger`**: Creates one `-manual-` Job owned by the live `batch/v1` CronJob.
- **`pod.debug`**: Appends a confirmed ephemeral debug container to the `ephemeralcontainers` subresource without privileged/host settings.
