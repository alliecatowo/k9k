+++
title = "Architecture"
weight = 50
+++

K9k is a macOS 26+ SwiftUI application with a bundled, long-lived Go helper. The UI is native macOS; Kubernetes semantics are owned by `k9k-core`. The helper uses direct Kubernetes Go clients and never relies on a separately installed K9s or `kubectl` for normal operations.

## Boundary

```text
K9k SwiftUI macOS app
  ├─ NavigationSplitView · Table · Inspector · Sheets · Swift Charts
  └─ Versioned NDJSON IPC (stdin / stdout)
        └─ Bundled k9k-core Go helper
              ├─ kubeconfig loading, disposable/read-only guards, and auth providers
              └─ client-go (typed, dynamic, discovery, metrics, SPDY)
                    └─ Kubernetes API server
```

Swift owns window lifecycle, navigation, tables, sheets, inspectors, searches, keyboard commands, user confirmation, and Liquid Glass where appropriate. It does not parse kubeconfig, implement Kubernetes authentication, or speak the Kubernetes wire protocol. Go owns client construction, discovery, resource identity, list/watch, typed operations, transport streams, and Kubernetes error normalisation.

## Components

| Area | Current location | Responsibility |
| --- | --- | --- |
| App entry and scenes | `K9k/App/K9kApp.swift` | macOS app lifecycle, main window, menu commands/shortcuts, Settings scene, shared store injection. |
| Runtime isolation | `K9k/App/AppRuntimeConfiguration.swift` | Parses `--disposable-only` (`K9K_DISPOSABLE_ONLY=1`), `--kubeconfig`, `K9K_DISPOSABLE_KUBECONFIG`, `--read-only`/`--writable`, and `K9K_INITIAL_READ_ONLY`; manages ephemeral `UserDefaults` suites and enforces APFS-safe `~/.kube` path/symlink boundaries. |
| IPC client | `K9k/IPC/CoreClient.swift` | Starts helper (`K9K_CORE_PATH` restricted to `#if DEBUG || K9K_ALLOW_HELPER_OVERRIDE`), writes NDJSON on a serial off-`@MainActor` queue with `SIGPIPE` disabled, decodes FIFO responses/events, reaps children on exit, and replays app-wide read-only policy, explicit kubeconfig path, and active context across helpers. |
| State store | `K9k/Services/ClusterStore.swift` (+ extensions) | Decomposed `@Observable` store coordinating connection, resource browser (progressive pagination + watch coalescing), navigation history, RBAC, workload actions, session-scoped terminal/logs, port forwards, manifests, observability, and K9s config. |
| Swift models & validators | `K9k/Models/` | `ClusterModels.swift`, focused recovery models (`KubeconfigStatusModels.swift`, `OperationalDiagnostic.swift`, `OnboardingRecoveryPresentation.swift`), unified `SensitiveMetadataRedactor.swift`, `FeatureLimits.swift`, `TerminalValidators.swift`, `KubernetesQuantityParser.swift`, `K9sViewColumns.swift`, and `ImageScanConfiguration.swift`. |
| Protocol | `Backend/internal/protocol/{protocol,operations}.go` | Version-1 request/envelope/error types, redaction/sanitization, and typed constants for all 58 operations, 23 events, 23 error codes, and 12 detail categories. |
| Kubernetes domain | `Backend/internal/kube/` | Decomposed package (`cluster.go`, `contexts.go`, `resources.go`, `workloads.go`, `observability.go`, `rbac.go`, `rbac_effective.go`, `relationships.go`, `helm.go`, `kubeconfig_status.go`, `errors.go`). |
| API dispatcher & DTOs | `Backend/internal/api/` | Decomposed server (`server.go`, `types.go`, `errors.go`, `summary.go`, `exec.go`, `streams.go`, `manifest.go`, `helm.go`, `handlers_*.go`) with 64-concurrency RPC semaphore. |
| Behavioural source | `.vendor/k9s` | Apache-2.0 K9s reference, pinned in `Docs/K9S_PARITY.md`; its TUI is not embedded. |

## Process lifecycle

1. K9k resolves `k9k-core` relative to `Bundle.main.resourceURL` (`K9K_CORE_PATH` is allowed only in `#if DEBUG || K9K_ALLOW_HELPER_OVERRIDE` builds and validated as an executable regular file).
2. `CoreClient.start()` launches `k9k-core serve` with pipes and retains the process/write handle. Under disposable-only mode, `CoreClient` propagates `K9K_DISPOSABLE_ONLY=1` using an allowlist environment scrubber.
3. Requests/events share stdout as NDJSON. Stderr is sanitized diagnostics only and must not be parsed as protocol.
4. On quit/deinitialization Swift terminates the child and closes stdin (`CoreProcessReaper` + `CoreClient.deinit`). The helper cancels watches, exec/attach, logs, and port forwards on EOF or signal.
5. Unexpected helper termination first clears the stale process and pipes, then fails outstanding continuations with `helperExited`; the next request launches a fresh helper instead of writing to a dead pipe.
6. Explicit shutdown, write failures, and cancellation resolve pending continuations rather than leaving work suspended. Incomplete NDJSON envelopes are capped at 8 MiB.

## Protocol contract

Transport is bidirectional newline-delimited JSON. Every message carries `version: 1`; request/response pairing uses `id`; long-running streams use `streamID`. Responses use `type: "response"`; asynchronous messages use a specific event type and stream ID.

Preserve group, version, resource, kind when known, namespace, name, UID, and resourceVersion. `ResourceSummary` is a display optimisation; it never replaces raw structured object data.

| Family | Operations | Lifecycle requirement |
| --- | --- | --- |
| Connection & kubeconfig | `health.ping`, `kubeconfig.status`, `kubeconfig.reload`, `context.list`, `context.inspect`, `context.select`, `context.update/rename/copy/delete`, `namespace.list` | Context change and kubeconfig reload stage every replacement client, atomically commit on success, and generation-fence all old streams. |
| Discovery | `discovery.list` | Returns scope, short names, preferred version, and optional partial group discovery warnings (`includeWarnings: true`). |
| Resources | `resource.list`, `resource.listPage`, `resource.get`, `resource.watch`, `resource.patch`, `resource.scale`, `resource.delete` | Raw object plus bounded projection; progressive paging, validated watch columns, and optional UID/resourceVersion preconditions. |
| Diagnostics | `resource.events`, `events.watch`, `metrics.list`, `relationships.get`, `rollout.history` | Bounded snapshots and live `events.watch` preferring `events.k8s.io/v1` with `core/v1` fallback; explicit unavailable/forbidden results. |
| Interactive streams | `logs.open`, `exec.open`, `exec.stdin`, `exec.stdin.close`, `exec.resize`, `attach.open` | Stream IDs, ordered data, drained EOF half-close, resize/cancellation semantics, and token-guarded exit cleanup. |
| Operations | `deployment.rollback`, `cronjob.trigger`, `node.drain`, `node.shell.resolve`, `pod.debug`, `portforward.open`, `portforward.resolveService`, `manifest.get/diff/diffImported/apply/applyBatch/applyMixed/deleteBatch` | Structured progress, completion, bounded Service resolution, and structured `kubernetes_error` details. |
| Security & extensions | `policy.readOnly`, `rbac.check`, `rbac.effective`, `config.summary/document/write`, `helm.history/inspect/repository.inspect/rollback/uninstall/upgrade.plan/upgrade` | Synchronous read-only enforcement (cancelling active exec/attach/portforward), RBAC review, SHA-locked config writes, and Helm SDK safeguards. |

`stream.cancel` is the common control operation across all 64 shared stream slots.

## Kubernetes client model

`Cluster` creates four clients from the selected kubeconfig context:

| Client | Use |
| --- | --- |
| `kubernetes.Interface` | Typed APIs where semantics matter: namespaces, pod logs, events (`events.k8s.io/v1` + `core/v1`), access reviews, exec/attach setup, rollout/rollback updates, and direct port-forward setup. |
| `dynamic.Interface` | Generic CRD/arbitrary GVR list/get/watch/patch/delete without a fixed resource list. |
| `discovery.DiscoveryInterface` | Preferred discovery, scope/kind/short names, REST mapping input, feature detection. |
| `metricsclient.MetricsV1beta1Interface` | Direct `metrics.k8s.io/v1beta1` Pod, container, and Node resource usage without invoking `kubectl top`. |

This follows K9s's `internal/client`, `dao`, `watch`, and `model` model. Focused Apache-2.0 domain logic may be adapted with attribution (`THIRD_PARTY_NOTICES.md`), but K9k must not embed tcell/tview or shell out to K9s.

## Concurrency and safety

- Go owns client state and cancels all long-lived stream contexts during context changes, kubeconfig reloads, or entering read-only mode.
- `CoreClient` is `@MainActor` with serial background pipe writes and FIFO chunk dispatch.
- Every request continuation resolves exactly once on response, failure, cancellation, timeout, or helper exit.
- Mutations support UID/resourceVersion preconditions; conflicts and forbidden errors remain distinct.
- `CoreClient` maintains app-wide generation-tracked state for `policy.readOnly`, `kubeconfig.reload`, and `context.select`, looping until all generations match before sending any ordinary request.

## Native macOS presentation mapping

| K9s terminal concept | K9k macOS representation |
| --- | --- |
| Resource command/table | Sidebar category/discovery browser and searchable, sortable native `Table` (`ResourceStatusStyle`). |
| `:ctx` / `:ns` | Toolbar/menu picker with visible persistent scope. |
| YAML/describe page | Detail inspector with syntax-highlighted raw JSON, reveal-gated Secrets, and structured sections. |
| Key hints/hotkeys | Menu commands, shortcuts, contextual toolbar, accessibility labels. |
| Confirmation modal | Native alert/sheet with snapshotted resource identity and irreversible-effect wording. |
| XRay tree | Native directed outline/graph (`RelationshipDirectionFilter`) with opt-in 20s refresh. |
| Log text view | Native streaming log view with batching, incremental filter, `⌘J` tail, `⌘G`/`⇧⌘G` match navigation, wrap, copy, save. |
| TUI suspension | Native SwiftTerm-backed AppKit terminal and native YAML editor; no process-wide suspension. |

Liquid Glass belongs to navigation, toolbars, inspectors, and transient controls where system materials improve orientation. Dense resource tables, logs, YAML, and errors prioritise contrast and legibility.

## Dependencies and verification

The pinned `.vendor/k9s` behavioural reference declares Go `1.25.8` (README minimum `1.23.x`) and Kubernetes `v0.35.3`. K9k's backend declares **Go `1.27.1`** (`mise.toml` pins Go `1.27.1`) and uses **`k8s.io/{api,apimachinery,client-go,metrics}` `v0.37.4`** together with **`helm.sh/helm/v3` `v3.22.2`**. Keep backend Kubernetes modules below `0.38.0` until `helm.sh/helm/v3` implements `DeleteWithResult`.

The app bundle is the product boundary: build places the architecture-appropriate helper (`-ldflags "-s -w"` in Release) and license notices in `K9k.app/Contents/Resources/`. Reproducible tooling/tasks live in `mise.toml`.

Verification sequence: Go formatting, `go vet`, and isolated `go test -race ./...`; all 13 standalone Swift test harnesses (`test-benchmark-history`, `test-namespace-favorites-menu`, `test-core-client-policy`, `test-disposable-quit-cleanup`, `test-port-forward-retry`, `test-log-stream-reload`, `test-wave3-core`, `test-wave4-views`, `test-wave5-part1`, `test-wave5-part2`, `test-onboarding-recovery`, `test-macos-ui-harness`, `check-workspace-geometry`); `test-archive-app.sh`; `check-tooling.sh` (including ShellCheck, `Scripts/lib/path-guard.rb`, `kind-tooling-test.sh`, and `test-preview-safety.sh`); offline 7-gate preview qualification (`Scripts/qualify-preview-archive.sh`); and isolated disposable Kind smoke testing (`Scripts/kind-smoke.sh`).
