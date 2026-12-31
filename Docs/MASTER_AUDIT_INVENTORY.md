# K9k Master Audit Inventory

- **Audit Baseline:** `main` at `3c9d8f1f0385a7793c2306cf8a766d834fd2afb5` (`v0.2.2` + `#61`)
- **Audit Scope:** 100% line-by-line review across Go backend (`Backend/`), Swift core/store/IPC (`K9k/App`, `K9k/IPC`, `K9k/Models`, `K9k/Services`, `K9k/Terminal`), all 39 SwiftUI feature views (`K9k/Features/`), CI/CD, scripts, packaging, fixtures, tests, unmerged branches, docs, and K9s parity.
- **Total Cataloged Findings:** 256 stream items across 7 audit streams (`G1`, `G2`, `S1`, `S2`, `S3`, `CI`, `DOC`), grouped into 7 execution waves plus owner-only external actions.

> [!NOTE]
> Cross-stream duplicates are explicitly cross-referenced (e.g., `S2-06` / `DOC-07`, `S3-01` / `DOC-01`, `S1-09` / `DOC-02` / `G2-14`) so every defect is tracked once and verified across all affected layers.

## Progress Summary

| Wave | Focus | Status | Key Areas |
| --- | --- | --- | --- |
| **Wave 1** | Tracking + Go Core (`protocol`, `config`, `cmd/k9k-core`, `go.mod`) | **Done** | Master inventory, changelog, roadmap, protocol redaction & constants, config disposable/TOCTOU/parser hardening, CLI & Go deps |
| **Wave 2** | Go API & Kube (`internal/api`, `internal/kube`) | **Done** | Disposable proxy/APFS/symlink isolation, read-only bypasses, exec stdin truncation, WaitGroup race, Helm tar/digest/history, watch/portforward/rollback/RBAC/relationships, `events.watch` + Service forward resolver |
| **Wave 3** | Swift Core, Store, IPC & App Shell | **Done** | `K9K_CORE_PATH`, OSC 8 scheme filter, APFS disposable isolation, `JSONValue.intValue`, `SIGPIPE`, `Dictionary` crash, `CoreClient` EOF/FIFO/sync/lifecycle, `ClusterStore` races/watch/RBAC/drain/Service-forward, `ImageScanPreferences`, `PulseHistoryExporter`, `WindowSizeConfigurator` |
| **Wave 4** | SwiftUI Core Views & Accessibility (incl. Issue #35) | **Done** | Secret redaction in Inspector/Export, right-click Delete target bug, Issue #35 accent/contrast legibility, interactive table sorting, `LogStreamView`, `PulseView`, `CommandPaletteView`, `K9kRootView`, `KubeconfigContextManagerView`, `SidebarView`, `RolloutHistorySection` |
| **Wave 5** | SwiftUI Operational Views | **Done** | `ManifestWorkspaceView` `created` filter & symlink safety, `ManifestEditorView` Apply fix, `K9sPluginRunnerView` safety/isolation/injection, `HTTPBenchmarkView` SSRF/OOM/IPv6, `PodFileTransferView` tar/leak/0644/mtime/async, Helm/SSH/ImageScan/NodeDrain/Terminal/SyntaxEditor/Scale/AccessCheck/EffectiveRBAC |
| **Wave 6** | CI/CD, Scripts, Packaging, Tooling & Test Harnesses | **Done** | `workflow_run` Dependabot workflow, Dependabot `k8s.io/* <0.38` guard, Ruby `Dir.home` -> `Etc.getpwuid` + shared path guard, `golangci-lint`, `notarize.sh`, `package-preview.sh`, `package-release.sh`, `release.yml`, `kind-seed.sh`, `kind-smoke-driver.rb`, `project.pbxproj`, `mise.toml`, ShellCheck, Helm/Config/Log tests |
| **Wave 7** | Documentation, Site Sync, Parity & Refactoring Sweep | **Done** | `Docs/IPC_PROTOCOL.md`, `Docs/SIGNING_AND_NOTARIZATION.md`, `Docs/ACCESSIBILITY_AND_DIAGNOSTICS.md`, `Docs/RELEASE_AUDIT.md`, `Docs/K9S_PARITY.md`, `README.md`, `THIRD_PARTY_NOTICES.md`, `NOTICE.md`, `Docs/site/` sync + `signing.md` + Zola checks, orphaned media removal, XRay opt-in default |
| **External** | Owner-Only GitHub / Apple Actions | Blocked (Owner) | Apple Developer ID & Notarization secrets, GitHub Ruleset `29962710` bypass removal, closing PRs #55/#62, deleting merged/superseded remote branches |

---

## Wave 1 — Tracking + Go Core (`protocol`, `config`, `cmd/k9k-core`, `go.mod`)

### Project Management & Tracking
- [x] `DOC-16a` Create `Docs/MASTER_AUDIT_INVENTORY.md`, `CHANGELOG.md`, and `ROADMAP.md` (repo root & `Docs/`)

### Protocol Security, Redaction & Typed Constants (`Backend/internal/protocol/`)
- [x] `G1-01a` [P0 Security] Redact `/System/Volumes/Data/Users/...` APFS firmlink paths in `protocol.go`
- [x] `G1-02` [P0 Security] Fix 6 credential-redaction bypasses in `SanitizeErrorMessage` regexes (`\"token\":\"...\"`, compound underscore/camelCase keys, JSON arrays, truncated/multiline quotes, `[REDACTED]`-prefix, quoted/Digest/custom-scheme `Authorization`/`Bearer`/`Basic`) (`protocol.go`)
- [x] `G1-03` [P0 Security] Recursively sanitize `Error.Details` in `Error.MarshalJSON` (`protocol.go`)
- [x] `G1-06` [P1 Security] Fix $O(N^2)$ DoS on repeated unclosed `BEGIN PRIVATE KEY` and truncated encrypted PEM (`Proc-Type:`/`DEK-Info:`) / double-escaped newline / short-chunk bypasses (`protocol.go`)
- [x] `G1-07` [P1 Security] Fix URL credential redaction preceding-char (`-https://...`) and RFC 3986 sub-delim password bypasses (`protocol.go`)
- [x] `G1-10` [P2 Security] Apply darwin case-folding to `replaceStaticUserHomePaths`, add `file://localhost/`, `` ` `` / `&` / `.` end boundaries, `EvalSymlinks` & `user.Current()` in `dynamicHomePrefixes`, linear-time ASCII fold (`protocol.go`)
- [x] `G1-12` [P2 Security] Fix JWT (`_`, JWE 5-part, whitespace-leading headers), standalone `Basic`, and `Cookie:`/`Set-Cookie:` redaction (`protocol.go`)
- [x] `G1-26` [P3 Bug] Normalize blank `Error.Message` in `MarshalJSON`, simplify `\[??` to `\[?`, tighten `looksLikePEMBodyToken` `=`/`/`, break `authEnd` on `]`/`}` (`protocol.go`)
- [x] `G2-20` [P1 Security] Cover `client-key`, `x-api-key`, `cookie`, `set-cookie`, `passphrase`, `session-token`, `aws-secret-access-key` and encrypted PEM headers (`protocol.go`, xref `G1-02`/`G1-06`)
- [x] `G2-39a` [P3 Refactor] Add typed IPC constants (`Op*`, `Event*`, `ErrCode*`, `ErrCategory*`) in `Backend/internal/protocol/operations.go`
- [x] `G1-21a` [P2 DeadCode] Add `protocol.FailureWithDetails(id, code, err, details)` for `api.Server.writeFailure` reuse (`protocol.go`)

### Config Isolation, I/O, Concurrency, Parsing & Plugin Features (`Backend/internal/config/`)
- [x] `G1-01b` [P0 Security] Reject macOS APFS firmlinks (`/System/Volumes/Data/Users/...`) via `os.SameFile` on existing ancestors + `/System/Volumes/Data` normalization in `checkDisposablePath` (`summary.go`)
- [x] `G1-04` [P1 Security] Fail closed in `resolveExistingDepth` on depth>=40/ELOOP/errors, resolve `..` incrementally across symlinks, pin directory fd (`os.OpenRoot`) for read/write TOCTOU protection (`summary.go`)
- [x] `G1-05` [P1 Security] Add bounded regular-file reader `readConfigFile` (1 MiB cap, reject FIFOs/devices) + enforce `checkDisposablePath` across `LoadDocument` and all 5 `Load*` functions (`config.go`, `summary.go`)
- [x] `G1-08` [P1 Security] Serialize `SaveDocument` with per-path mutex + advisory `flock`, re-verify SHA256 under lock, call `Sync()` before `Close()`/`Rename` (`summary.go`)
- [x] `G1-13` [P2 Bug] Strictly validate `View.Sort()` direction (`asc|desc`), empty column, extra colons, case, and whitespace; validate `sortColumn` in `ParseViews` (`types.go`, `parse.go`)
- [x] `G1-14` [P2 Bug] Fix `isPluginNode` value-kind checks, YAML aliases/merge keys in `parsePluginMap`/`normalizeArgs`, accept `!!bool` args, reject empty/whitespace names & empty scopes (`parse.go`)
- [x] `G1-15` [P2 Bug] Validate non-empty fields in `ParseAliases`, `ParseHotkeys`, `ParseViews`, and detect duplicate trimmed keys deterministically via `yaml.Node` (`parse.go`)
- [x] `G1-16` [P2 Bug] Assign trimmed `directory`, ignore relative `XDG_CONFIG_HOME` in ordinary mode, add fail-closed `default:` in `validateDocument` (`summary.go`)
- [x] `G1-18` [P2 Security] Handle macOS APFS Unicode NFC/NFD normalization in `pathWithin` (`summary.go`)
- [x] `G1-20` [P2 MissingFeature] Scan `<dir>/plugins/*.yaml` in `LoadSummary` and parse `inputs`/`overwriteOutput`/`pipes` (defaulting `Confirm=true` when `inputs` is non-empty) (`parse.go`, `types.go`, `summary.go`)
- [x] `G1-21b` [P2 DeadCode] Remove unused `View.HasColumns()` (verify unreferenced) and wire `View.Sort()` in `ParseViews` (`types.go`, `parse.go`)
- [x] `G1-24` [P3 Bug] Separate empty `source` vs empty `target` errors in `ParseJumps`; name all `yaml.Kind` values in `yamlKind` (`parse.go`)
- [x] `G1-25` [P3 Bug] Document symlink replacement / empty-vs-missing SHA256 semantics; remove redundant `temporary.Chmod(0o600)` (`summary.go`)
- [x] `G1-27` [P3 Refactor] Generic `sortedValues` helper, deduplicated `LoadSummary` load blocks, extract `rawJump`, fix `LoadPlugins`/`LoadJumps` doc comments, safe `accountHomeDirectory` accessor (`summary.go`, `config.go`, `parse.go`)

### CLI & Go Dependencies (`Backend/cmd/k9k-core/`, `Backend/go.mod`)
- [x] `G1-11` [P2 Security] Sanitize stderr output in `serve()` with `protocol.SanitizeErrorMessage` (`main.go`)
- [x] `G1-17` [P2 Bug] Fix `serve -h extra` error message and clarify `usageText` synopsis (`main.go`)
- [x] `G1-23` [P3 Bug] Check `io.WriteString(stdout, ...)` errors in `run()` (`main.go`)
- [x] `G1-27b` [P3 Refactor] Deduplicate unknown flag/command formatting in `main.go` and `shouldStrip*TestEnvKey` in `main_test.go`/`cli_test.go`
- [x] `G1-19` [P2 Dependency] Align indirect `k8s.io/*` modules to `v0.37.4` (staying off `v0.38.0` for Helm v3.22.2 compatibility); switch direct `gopkg.in/yaml.v3` imports to `go.yaml.in/yaml/v3` (`go.mod`, `parse.go`, `api/helm.go`)
- [x] `G1-28` [P3 Dependency] Bump `go 1.27.0` -> `go 1.27.1` in `Backend/go.mod`

### Wave 1 Tests
- [x] `G1-22` [P2 Test] Add regression tests across `protocol_test.go`, `disposable_isolation_test.go`, `summary_test.go`, `parse_test.go`, `cli_test.go`, `main_test.go`
- [x] `G1-29` [P3 Test] Fix `Jumps` check in `summary_test.go`, `EvalSymlinks` error check + darwin case folding in `main_test.go`, `aliasesFile` -> `"aliases"` in `disposable_isolation_test.go`, `defer stdinPipe.Close()` in `cli_test.go`

---

## Wave 2 — Go API & Kubernetes (`Backend/internal/api/`, `Backend/internal/kube/`)

### Critical Isolation, Concurrency & Read-Only Fixes
- [x] `G2-01` [P0 Security] Disposable-only `~/.kube` APFS case-insensitivity, dangling symlink, firmlink, and `realHome` symlink bypasses (`kubeconfig_status.go`)
- [x] `G2-02` [P0 Security] Set `restConfig.Proxy = func(*http.Request) (*url.URL, error) { return nil, nil }` in disposable mode (`kubeconfig_status.go`)
- [x] `G2-03` [P0 Security] Execute `policy.readOnly` synchronously in `readRequests`; add `helm.upgrade.plan`, `exec.stdin`, `exec.stdin.close`, `exec.resize` to `protectedReadOnlyOperation`; cancel active exec/attach/portforward on `setReadOnly(true)` (`server.go`)
- [x] `G2-04` [P0 Bug] Drain queued `execInput.chunks` before EOF on `exec.stdin.close` (`server.go`)
- [x] `G2-05` [P0 Bug] Guard `s.work.Add(1)` against `s.work.Wait()` race on `ctx.Done()` in `Server.Run`/`readRequests` (`server.go`)
- [x] `G2-06` [P1 Security] Fix redaction bypasses in `kubeconfig_status.go`, `rbac_effective.go`, `startWatch` (`watch.Error`), and `Cluster.CheckAccess` (`server.go`, `kubeconfig_status.go`, `rbac_effective.go`, `cluster.go`)
- [x] `G2-07` [P1 Security] Fix `loadBoundedHelmArchive` bare `".."` check, NUL bytes, duplicate entries, gzip `LimitReader`, and `TypeDir` header count bomb (`kube/helm.go`)
- [x] `G2-08` [P1 Security] Inspect empty-keyed `AuthInfo`, validate `restConfig` auth/file fields, run disposable check before `ClientConfig()` (`kubeconfig_status.go`)
- [x] `G2-09` [P1 Bug] Token-guard `s.execs` cleanup (`unregisterExecSessionToken`) for reattached terminal sessions (`server.go`)
- [x] `G2-10` [P1 Bug] Fix `EffectiveRBAC` cross-namespace `RoleBinding`s, `User: system:serviceaccount:...` grants, and `APIGroup` checks (`rbac_effective.go`, `server.go`)
- [x] `G2-11` [P1 Bug] Strip `pod-template-hash`, verify `deployment.UID`, check `Spec.Replicas`, wrap `ErrManifestIdentityMismatch` in `RollbackDeployment` (`cluster.go`)
- [x] `G2-12` [P1 Bug] Cap log lines well below 8 MiB, cap `PlanHelmUpgrade` `Notes` to 1 MiB, cap `manifestDiffValue` sizes (`server.go`, `kube/helm.go`)
- [x] `G2-13` [P1 Bug] Require namespace or paginate `helmHistory` using `PartialObjectMetadata` and label selector (`api/helm.go`)
- [x] `G2-14` [P1 Bug] Register `context.AfterFunc(watchContext, watcher.Stop)`, check `watchContext.Err()`, validate `params.Columns`, handle `watch.Error` explicitly (`server.go`)
- [x] `G2-15` [P1 Bug] Fix `startPortForward` duplicate response on context switch, goroutine leak, and un-cancellable SPDY dial (`server.go`, `cluster.go`)
- [x] `G2-16` [P1 Bug] Normalize `KubeconfigReference.UsedBy` nil slice to `[]string{}` (`cluster.go`, `types.go`)
- [x] `G2-17` [P1 Bug] Serialize kubeconfig mutations, handle empty `c.context`, prevent post-write reload TOCTOU (`cluster.go`)
- [x] `G2-18` [P1 Security] Include active context/cluster + length prefixes in `helmUpgradeDigest`; pre-check `encodedSecretData` size before base64 decode (`api/helm.go`)
- [x] `G2-19` [P1 Bug] Route `writeFailure` through `protocol.FailureWithDetails`; handle JSON marshal / broken-pipe errors in `Server.write` (`server.go`)

### Medium/Low Backend Fixes & Parity Capabilities
- [x] `G2-21` [P2 Bug] Bound `Cluster.Discovery` HTTP timeout/context and sort deterministically by `(Kind, Group, Version, Resource)` (`cluster.go`)
- [x] `G2-22` [P2 Bug] Avoid disk I/O under `c.mu.RLock()` in `helmActionConfiguration` and attach `ctx` via `WrapTransport` (`kube/helm.go`)
- [x] `G2-23` [P2 Bug] Fix `relationships.go` `matchExpressions`, empty-label matching, duplicate `selects`/`routes`, bogus `PVC -> Pod` edges
- [x] `G2-24` [P2 Bug] Fix `relationships.go` false depth truncation, cluster-scoped owner namespaces, duplicate `ref:`/`uid:` nodes, `O(N*M)` walks, missing `Node`/`Ingress` TLS edges, unified status
- [x] `G2-25` [P2 Bug] Skip multi-line comment-only YAML documents in `parseManifestYAMLDocuments` (`server.go`)
- [x] `G2-26` [P2 Bug] Fix `manifestOperationError` 404/5xx classification and use `Get` instead of `Manifest` in `applyManifestBatch` (`server.go`)
- [x] `G2-27` [P2 Security] Validate `resourceParams.validateResource` GVR/chars, bound/confirm `resource.scale`, use `fields.OneTermEqualSelector`, limit `Events` (`server.go`, `cluster.go`)
- [x] `G2-28` [P2 Bug] Distinguish object-level `404` from missing Metrics API in `normalizeMetricsError` (`cluster.go`)
- [x] `G2-29` [P2 Bug] Fix `"eof"` substring match, bare `401`/`403` false positives, and `deployment.rollback` `Verb` (`errors.go`, `server.go`)
- [x] `G2-30` [P2 Bug] Unify `kube.Summarize`/`api.Summarize` & `humanDuration`, default omitted `spec.replicas` to 1, handle `DaemonSet` 0 desired & terminating `Pod` (`server.go`, `cluster.go`)
- [x] `G2-31` [P2 Bug] Skip completed Pods in `DrainNode` and check `owner.Controller` in `isDaemonSetPod` (`cluster.go`)
- [x] `G2-32` [P2 Bug] Pass workload `LabelSelector` in `RolloutHistory`; trim trailing `.-` and lengthen random suffix in `TriggerCronJob` (`cluster.go`)
- [x] `G2-33` [P2 Bug] Set `Age` & require `payload.Version == request.Revision` in `helmInspect`; denylist `"unknown"` status; reject query/fragment in `inspectHelmRepositoryConfig` (`api/helm.go`)
- [x] `G2-34` [P2 Bug] Bound concurrent RPC goroutines (semaphore 64), serialize `context.select`/`kubeconfig.reload` order, validate target before killing streams (`server.go`)
- [x] `G2-35` [P2 MissingFeature] Populate structured `ErrorDetails` on `helm.*`, `manifest.deleteBatch`, CRUD, workload, `rbac.effective`, `relationships.get` (`server.go`, `api/helm.go`)
- [x] `G2-37` [P3 DeadCode] Remove dead `resolveRelationshipNode`, `addNode`, `addEdge`, `parseGVR`, `IsNotFound`, `unregisterStream`, `registerStream*`, `activeStreamCount`, `resource.cancel`, `resource.watch.cancel`
- [x] `G2-38` [P3 Bug] Double JSON decode, `rbac_effective` stable sort, redundant `item.Name` check, empty `Containers` check, `pod.debug` validation/random suffix, sanitize `UninstallHelm` info, redact `Cluster.reload` errors, stale comment in `errors.go`, ambiguous `.` path keys, `subtle.ConstantTimeCompare` on SHA256 digest, clarify RBAC 512 scan cap
- [x] `DOC-05a` / `K9K-OPS-005` [P0 Parity] Implement `events.watch` IPC stream preferring `events.k8s.io/v1` with `core/v1` fallback (`api`, `kube`)
- [x] `DOC-14a` / `K9K-PERF-009` [P1 Parity] Add bounded backend `portforward.resolveService` helper (no raw unpaginated `resource.list`)
- [x] `DOC-14b` / `K9K-MUT-007` [P1 Parity] Support optional UID/resourceVersion preconditions on `resource.delete`/`resource.patch`/`resource.scale`
- [x] `DOC-10` [P1 ContractDrift] Return partial group discovery warnings from `discovery.list` (`cluster.go`, `types.go`)
- [x] `DOC-23a` [P2 ContractDrift] Validate `params.Columns` (<=32, `validateProjectionPath`) in `startWatch` (`server.go`)
- [x] `G2-36` [P2 Test] Add `Backend/internal/kube/helm_test.go` + security/concurrency/edge-case tests in `internal/api` and `internal/kube`
- [x] `G2-39b` [P3 Refactor] Decompose monolithic `server.go` (3,462L) & `cluster.go` (1,637L) into cohesive files (`summary.go`, `exec.go`, `streams.go`, `manifest.go`, `handlers_*.go`, `contexts.go`, `resources.go`, `workloads.go`, `observability.go`, `rbac.go`)

---

## Wave 3 — Swift Core, Store, IPC & App Shell (COMPLETE — verified via all 9 Swift suites incl. `Wave3CoreTests` `S1-55` + `xcodebuild Debug`)

- [x] `S1-01` [P0 Security] Gate `K9K_CORE_PATH` behind `#if DEBUG` / non-release, validate executable regular file, return `nil` on missing helper (`CoreClient.swift`)
- [x] `S1-02` / `S3-08` [P0 Security] Restrict OSC 8 terminal hyperlinks to `http`/`https` with non-empty host; decode UTF-8 before clearing pasteboard on OSC 52 (`KubernetesTerminalView.swift`)
- [x] `S1-03` [P0 Security] Fix disposable-only APFS case-insensitivity, `/System/Volumes/Data` firmlink, and symlink-hop fail-closed checks (`AppRuntimeConfiguration.swift`)
- [x] `S1-05` [P0 Security] Replace `Int(value)` with `Int(exactly: value)` in `JSONValue.intValue` (`ClusterModels.swift`)
- [x] `S1-06` [P0 Bug] Disable `SIGPIPE` (`F_SETNOSIGPIPE` + `SIG_IGN`) and move helper pipe writes off `@MainActor` (`CoreClient.swift`, `K9kApp.swift`)
- [x] `S1-07` [P0 Bug] Deduplicate paginated rows in `appendResourcePage` and use `uniquingKeysWith:` in `resourceIndexByID` (`ClusterStore.swift`)
- [x] `S1-08` / `S3-31a` [P1 Bug] Fix `updateNodeDrainAccess()` API group from `"policy"` to `""` (`ClusterStore.swift`)
- [x] `S1-09` / `DOC-02` [P1 Bug] Fix `"resource.event"` -> `"resource.watch.event"`, handle `"resource.watch.started"` and `ERROR` watch events (`ClusterStore.swift`)
- [x] `S1-10` [P1 Bug] Clear `readabilityHandler` on EOF, serialize chunk dispatch FIFO, fail continuations on malformed envelopes, drain lines before buffer cap, replace `closeFile()` with `try? close()` (`CoreClient.swift`)
- [x] `S1-11` [P1 Security] Loop policy/kubeconfig/context generation sync until all match before `sendRequest`; avoid stale generation clobbering; increment generation on explicit same-path reload (`CoreClient.swift`)
- [x] `S1-12` [P1 Bug] Prevent `CoreClient.cancel(streamID:)` from relaunching stopped helper; call `portForwardAttempts.relinquishAll()` in `shutdown()`; guard `!isShutDown` (`CoreClient.swift`, `ClusterStore.swift`)
- [x] `S1-13` [P1 Bug] Add `CoreClient.deinit` cleanup and process reaper on `willTerminateNotification` (`CoreClient.swift`)
- [x] `S1-14` [P1 Bug] Decode missing/`null` `KubeconfigReference.usedBy` safely as `[]` (`ClusterModels.swift`)
- [x] `S1-15` [P1 Bug] Update `CoreClient.applicationSelectedContext`, `kubeconfigStatus`, and `savedResourceQueries` on `renameKubeContext` / `deleteKubeContext` (`ClusterStore.swift`)
- [x] `S1-16` [P1 Bug] Add `contextGeneration` & `isSelectingContext` guards to `connect()`, `loadClusterAfterContextReady()`, `loadNamespaces()`, and recover on failed `reloadKubeconfig()` (`ClusterStore.swift`)
- [x] `S1-17` [P1 Security] Block persisting inline secrets in `ImageScanPreferences.save`; reject directories as executables; trim executable path; broaden secret detection (`ImageScanConfiguration.swift`)
- [x] `S1-18` [P1 Bug] Fix `PulseHistoryExporter.csv` locale-corrupted numbers and `\r` CSV escaping (`PulseHistoryExporter.swift`)
- [x] `S1-19` / `S2-20` [P1 Bug] Scope `WorkspaceCommandRouter` / window command routing (and `ClusterStore` per `K9K-APP-025`) to focused key window (`K9kApp.swift`, `WorkspaceCommandRouter.swift`)
- [x] `S1-20` [P1 Bug] Add `context.{update,rename,copy,delete}` and `exec.{stdin,stdin.close,resize}` to `contextIndependentOperations` (`CoreClient.swift`)
- [x] `S1-21` [P1 Bug] Add `contextGeneration` & target-identity checks across mutating `ClusterStore` methods; guard `activeExecStreamID == streamID` on `openNodeShell` failure (`ClusterStore.swift`)
- [x] `S1-23` [P2 Bug] Guard `window.windowNumber > 0` with `CGWindowID(exactly:)` and move PNG encoding off main thread (`WindowScreenshotExporter.swift`)
- [x] `S1-24` [P2 Bug] Apply settle-and-discard ownership guards to `resource.watch`, `openPortForward`, `openExec`, `openAttach`, `openNodeShell` (`ClusterStore.swift`)
- [x] `S1-25` [P2 Bug] Surface `exec.error` `message` and `exitCode` instead of silently dropping (`ClusterStore.swift`)
- [x] `S1-26` / `DOC-08e` [P2 Bug] Map `kubernetes_error`, helper/transport errors, and conflict/stale codes explicitly in `CoreErrorCategory` (`RecoveryModels.swift`, `ClusterStore.swift`)
- [x] `S1-27` / `S2-09` / `S3-13` [P1 Security] Unify `SensitiveMetadataRedactor`, `RootDiagnosticsRedactor`, and `ImageScanOutputRedactor` into one precompiled redactor covering truncated multiline PEM, all `scheme://userinfo@`, extra auth schemes, JSON secrets, and darwin case-insensitive paths
- [x] `S1-28` [P2 Bug] Fix `K9sViewColumns` DaemonSet paths, `isFinite` sort guard, fractional-second ISO8601 cache, float projections, 256-char / 32-column caps, cached regexes (`K9sViewColumns.swift`, `ClusterStore.swift`)
- [x] `S1-29` [P2 Bug] Add `contextGeneration` & generation guards to `loadPulseMetrics`, `loadEvents`, and all `update*Access()` methods (`ClusterStore.swift`)
- [x] `S1-30` / `K9K-PERF-009` [P2 Bug] Fix `resolveServiceForward` unhydrated Service fetch, empty selector guard, terminating Pod exclusion, and wire backend `portforward.resolveService` (`ClusterStore.swift`)
- [x] `S1-31` [P2 Bug] Configure `WindowSizeConfigurator` on attach/screen-change notifications only, skip fullscreen (`WindowSizeConfigurator.swift`)
- [x] `S1-32` [P2 Bug] Scope `K9K_DISPOSABLE_KUBECONFIG` to disposable mode, last-flag-wins for `--read-only`/`--writable`, skip `argv[0]`, accurate error copy, validate suite name in `init` (`AppRuntimeConfiguration.swift`, `ClusterStore.swift`)
- [x] `S1-33` [P2 Bug] Cap `savedResourceQueries` at 100 in `saveSelectorQuery` and validate namespace on apply (`ClusterStore.swift`)
- [x] `S1-34` / `DOC-05b` / `K9K-PERF-006` [P0 Parity] O(1) `resource(for:)`, keep `loadedResourceCount` in sync, publish page 1 immediately (progressive pagination), coalesce watch ticks, avoid full re-filter on hydration (`ClusterStore.swift`)
- [x] `S1-35` [P2 Bug] Pass `deploymentType` in `rollbackDeploymentRevision`; fix `openLogs` fast non-follow `owned` race, `sinceSeconds >= 1`, `!isShutDown` (`ClusterStore.swift`)
- [x] `S1-36` [P2 Bug] Update `KubernetesTerminalView.Coordinator` closures in `updateNSView` (`KubernetesTerminalView.swift`)
- [x] `S1-37` / `S2-11` [P1 Bug] Route `⌘R` `.refresh` to active Pod Logs via `WorkspaceCommandRouter` (`K9kApp.swift`, `WorkspaceCommandRouter.swift`, `LogStreamView.swift`, `K9kRootView.swift`)
- [x] `S1-38` [P2 Bug] Single-pass deterministic `resolvedJumpValue` and unlisted valid namespace support in `performCustomJump` (`ClusterStore.swift`)
- [x] `S1-39` [P2 Bug] Make `Identifiable.id` unique on `KubeconfigDiagnostic`, `EffectiveRBACRule`, `ImageScanFinding`, `ClusterEvent` (`ClusterModels.swift`, `EffectiveRBACModels.swift`, `ImageScanConfiguration.swift`)
- [x] `S1-40` [P2 Security] Disable window frame autosave / restorable state and set explicit panel `directoryURL` in disposable-only mode (`K9kApp.swift`, `AppRuntimeConfiguration.swift`, `WindowSizeConfigurator.swift`)
- [x] `S1-44` [P3 DeadCode] Remove dead `NavigationDestination`, unused `ClusterStore` wrappers (`refreshDiscovery`, `checkAccess`, `sendExecInput`, `importManifestBatch`), unused `EffectiveRBACModels` & `RecoveryModels` & `PortForwardAttemptCoordinator` helpers
- [x] `S1-45` [P3 Bug] Add optional `override`/`keepHistory` on `K9sHotkey`/`K9sPlugin` and surface created Job name on `CronJob` trigger
- [x] `S1-46` [P3 Bug] Include `nonResourceURLs: ["*"]` and subresource wildcards in `EffectiveRBACRule.isWildcard`; include `bind`/`escalate`/`impersonate` in `mutatingVerbs`
- [x] `S1-47` [P3 Bug] Fallback to `"~/.kube/config"` when `KUBECONFIG=""` in `KubeconfigStatus.primaryPathDisplay`
- [x] `S1-48` [P3 Bug] Fix `OperationalDiagnostic.forRolloutHistory` empty-group branch and version
- [x] `S1-49` [P3 Bug] Immediate retry (`delay = 0`) on `retryPortForward`
- [x] `S1-50` [P3 Bug] Recheck `portForwardAttempts.isCurrent` between `resolveServiceForward` and `portforward.open`
- [x] `S1-51` [P3 Security] Use allowlist environment scrubbing in `CoreClient.start()` for disposable-only mode
- [x] `S1-52` [P3 Bug] Guard `oldValue != newValue` in `ClusterStore` `didSet` observers
- [x] `S1-53` [P3 Bug] Cache `processConfiguration` in `CoreClient`; add `WorkspaceGeometry.defaultWindowHeight`
- [x] `S1-54` [P3 Refactor] Move `InspectorSection` to `K9k/Models/`, replace guarded `!` unwraps, avoid `DispatchQueue.main.sync` deadlock risk in `TerminationObserver`
- [x] `S1-42` [P2 Refactor] Decompose `ClusterStore.swift` (3,460L) into cohesive extensions (`+Connection`, `+ResourceBrowser`, `+NavigationHistory`, `+RBAC`, `+WorkloadActions`, `+TerminalAndLogs`, `+PortForward`, `+Manifests`, `+Observability`, `+K9sConfig`)
- [x] `S1-43` [P2 Refactor] Split `RecoveryModels.swift` (1,762L) into focused model files

---

## Wave 4 — SwiftUI Core Views & Accessibility (incl. Issue #35)

- [x] `S2-01` [P0 Security] Redact `Secret` payloads in Inspector Raw JSON behind explicit reveal gate; never cache Secrets in `rawJSONCache`; clear cache on context/kubeconfig change (`ResourceInspectorView.swift`)
- [x] `S2-02` [P0 Security] Exclude `raw` Secret data from `Export -> Save Visible Rows as JSON…` using lean export DTO (`ResourceBrowserView.swift`)
- [x] `S2-03` [P0 Bug] Fix right-click context menu `Delete…` and `Copy Name` acting on `store.selectedResources` instead of right-clicked `selection` (`ResourceBrowserView.swift`)
- [x] `S2-04` / `S3-03` [P0 Security] Disable `K9s Plugins` menu in Read-only and Disposable-only modes (`K9kRootView.swift` + `K9sPluginRunnerView.swift`)
- [x] `S2-05` [P1 Accessibility] **Issue #35**: Replace `AnyView`/`AnyShapeStyle` cells in `ResourceBrowserView` with concrete views observing `@Environment(\.backgroundProminence)`, `@Environment(\.colorSchemeContrast)`, `@Environment(\.colorScheme)` for Pink/Blue/Graphite focused & inactive selections + VoiceOver status preservation
- [x] `S2-06` / `DOC-07` [P1 Bug] Implement interactive `TableColumn` sorting with `SortComparator<ResourceSummary>` delegating to `K9sViewColumn.compare` (`ResourceBrowserView.swift`)
- [x] `S2-07` [P1 Security] Disable `Port Forward…` and Settings K9s config `Edit` in Read-only Mode (`K9kRootView.swift`, `SettingsView.swift`)
- [x] `S2-08` [P1 Security] Redact Secret-bearing annotations (`last-applied-configuration`) behind reveal gate and summarize long collapsed annotations for VoiceOver (`ResourceInspectorView.swift`)
- [x] `S2-10` [P1 Security] Redact error/diagnostic text in `KubeconfigContextManagerView`, `PulseView` (and JSON export), and `ResourceInspectorView` (`deleteAccess.reason`)
- [x] `S2-12` [P1 Bug] Fix `LogStreamView`: pass `follow: !previous`, track `loadedContainerID`, salvage debounced `LogStreamReloadScheduler` (`audit/dec17-wave2-c`), guard `onDisappear` `closeLogs(ifMatching:)`
- [x] `S2-13` [P1 Bug] Fix `LogStreamView`: wrapping (`wrapsLines ? .vertical : [.vertical, .horizontal]`), deduplicate Jump-to-Latest control, scroll to latest on filter clear, track matching pending count above conditional branches (`LogStreamView.swift`, salvage `⌘J` / `LogStreamTail` from `fix/dec17-writer7`)
- [x] `S2-14` [P1 Performance] Batch incoming log lines & incrementally filter `LogLineEntry` instead of rebuilding 10k entries inside `body` (`LogStreamView.swift`, `ClusterStore.swift`)
- [x] `S2-15` [P1 Bug] Replace boolean `isPresented` + live `store.resource` sheet closures with immutable `.sheet(item:)` snapshots (`K9kRootView.swift`, `RolloutHistorySection.swift`)
- [x] `S2-16` [P1 Bug] Surface sheet-local errors inline inside `KubeconfigContextManagerView`, `LogStreamView`, `PulseView` instead of hidden parent alert
- [x] `S2-17` [P1 Bug] Dismiss/reset `PulseView` & `portForwardListPresented` on context switch and same-name kubeconfig reload via `contextSessionGeneration` (`K9kRootView.swift`, `PulseView.swift`)
- [x] `S2-18` [P1 Bug] Fix `PulseView` Kubernetes SI/binary quantity parser, unavailable `"—"` display, duplicate stale refresh sample, structured `.task` polling loop (`PulseView.swift`)
- [x] `S2-19` [P1 Bug] Fix `CommandPaletteView`: gate actions during `isLoading`/`isSelectingContext` (incl. `fix/palette-during-switch` intent), fix double Return submit, fix empty-query `.prefix(24)` hiding resources + relevance scoring, no-op active context re-select (`CommandPaletteView.swift`)
- [x] `S2-21` [P1 Bug] Gate single-resource menu actions on `store.singleSelectedResource` (`count == 1`) and CronJob trigger on `selectedCronJobResource != nil` (`K9kRootView.swift`)
- [x] `S2-22` [P1 Bug] Fix `ResourceInspectorView.rolloutDetails` for `ReplicaSet`/`ReplicationController`, omitted `spec.replicas`, Deployment `available`, DaemonSet 0 desired
- [x] `S2-23` [P1 Bug] Fix `KubeconfigContextManagerView` rename trim/collision/in-flight race, Duplicate free-text DNS-1123 namespace, silent `preInspectContexts`, cache invalidation on reload, >30 indicator
- [x] `S2-24` [P1 Bug] Disable toolbar `Namespace` menu when disconnected; filter quick-switch favourites to current cluster (`K9kRootView.swift`)
- [x] `S2-25` [P2 Security] Snapshot & include target identity/count in destructive confirmation dialogs; confirm `Uncordon` (`K9kRootView.swift`)
- [x] `S2-26` [P2 Bug] Key `SettingsView` `defaultNamespace` on context+namespace, use `.formStyle(.grouped)` with height bounds (`SettingsView.swift`)
- [x] `S2-27` [P2 Bug] Move `.navigationTitle(resource.name)` to compact sheet wrapper only (`ResourceInspectorView.swift`, `K9kRootView.swift`)
- [x] `S2-28` [P2 Bug] Pause/backoff inspector Events poller on transient errors, preserve diagnostic, include date on older events (`ResourceInspectorView.swift`, `ClusterStore.swift`)
- [x] `S2-29` [P2 Bug] List `ConfigMap.binaryData` keys and verify `apps/v1` + Deployment controller owner before mounting `RolloutHistorySection` (`ResourceInspectorView.swift`)
- [x] `S2-30` [P2 Bug] Show partial pagination error banner, disable empty Export, export active columns + `\r` escape, reset title on `nil` selection (`ResourceBrowserView.swift`)
- [x] `S2-31` [P2 Bug] Fix `SidebarView` preferred API groups for non-core resources, handle nil deselection, remove async `Task` wrapper flicker (`SidebarView.swift`)
- [x] `S2-32` [P2 Bug] Guard namespace reload on `namespaced == true`; refresh namespaces on `⌘R` when ready (`K9kRootView.swift`)
- [x] `S2-33` [P2 Bug] Disable `"Connect"` on blocked disposable contexts; prefill `CustomNamespaceSheet` only if valid DNS-1123 + Escape/Reduce Motion (`OnboardingRecoveryView.swift`)
- [x] `S2-34` [P2 Bug] Dismiss `NavigationHelpView` immediately before `openRecentNavigation`, disable when disconnected/switching (`NavigationHelpView.swift`)
- [x] `S2-35` [P2 Bug] Require `!revision.active` in `RolloutRevisionInspectionView.canRollback`, fix ReplicaSet metadata attribution, fix timeline rail boundaries & height (`RolloutHistorySection.swift`)
- [x] `S2-36` [P2 Accessibility] `.disabled(!inspectorIsPresented)` on collapsed in-flow inspector, fix split minWidth when sidebar collapsed, respect Reduce Motion in menu triggers (`K9kRootView.swift`)
- [x] `S2-37` [P2 Accessibility] Contrast, Reduce Motion, Escape, VoiceOver labels, `AXChartDescriptor` across `KubeconfigContextManagerView`, `OnboardingRecoveryView`, `PulseView`, `RolloutHistorySection`, `LogStreamView`, `SidebarView`, `ResourceInspectorView`
- [x] `S2-38` [P2 DeadCode] Remove unused `imageScanPresented` binding, unreachable `metricsUnavailableMessage` branch, reconcile `NamespaceFavoritesMenu`
- [x] `S2-39` [P2 Performance] Evaluate `CommandPaletteView.matches` once, cache redacted strings, key 11 inspector `ForEach` loops stably, cache `customColumns` & sidebar lookups
- [x] `S2-40` [P2 Unfinished] Add search field + `⌘G`/`⇧⌘G` docs in `NavigationHelpView`; add `Retry`/`Check Access…` actions in `PulseView` unavailable state
- [x] `S2-42` [P3 Bug] Minor polish across `KubeconfigContextManagerView`, `ResourceInspectorView`, `NamespaceFavoritesMenu`, `SidebarView`, `CommandPaletteView`
- [x] `S2-41` [P3 Refactor] Split `K9kRootView` (`SettingsView`), `OnboardingRecoveryView` helpers, `ResourceInspectorView` subviews; unify status/icon helpers

---

## Wave 5 — SwiftUI Operational Views (27 Views)

- [x] `S3-01` / `DOC-01` [P0 Security] Filter `ManifestWorkspaceView` removal strictly to `created == true` items (`ManifestWorkspaceView.swift`)
- [x] `S3-02` / `S1-04` [P0 Bug] Call sheet-scoped manifest edit access check in `ManifestEditorView` so **Apply…** works (`ManifestEditorView.swift`, `ClusterStore.swift`)
- [x] `S3-04` [P0 Security] Eliminate double-interpretation shell injection in `K9sPluginRunnerView` — execute directly via `Process` with env vars (`K9sPluginRunnerView.swift`)
- [x] `S3-05` [P0 Security] Inject `KUBECONFIG`, `$CONTEXT`, `$CLUSTER` from `ClusterStore` into `K9sPluginRunnerView` and show target context in confirmation (`K9sPluginRunnerView.swift`)
- [x] `S3-06` [P0 Security] Disable HTTP redirects via `URLSessionTaskDelegate` in `HTTPBenchmarkView` (`HTTPBenchmarkView.swift`)
- [x] `S3-07` [P0 Security] Reject leading-`-`/control-char path components and pass `--` before `tar` operand in `PodFileTransferView` (`PodFileTransferView.swift`)
- [x] `S3-09` [P1 Security] Add confirmation dialog (destructive on `desired == 0`) to `ScaleWorkloadView` (`ScaleWorkloadView.swift`)
- [x] `S3-10` / `DOC-27e` [P1 Security] Enforce Read-only Mode in UI across `DebugContainerView`, `HelmReleaseInspectionView`, `HelmUpgradeView`, `K9sConfigEditorView`, `NodeShellView`, `PortForwardView`, `PortForwardListView`, `TerminalSessionView`
- [x] `S3-11` [P1 Security] Gate `Secret` display in `ManifestEditorView` / `ManifestDiffView` behind explicit acknowledgement + concealed/transient pasteboard flags
- [x] `S3-12` [P1 Security] Validate OCI image refs in `ImageScanView.targets(for:)` blocking `file:`, `dir:`, `sbom:`, `oci-dir:`, `docker-archive:` (`ImageScanView.swift`)
- [x] `S3-14` [P1 Security] Harden `HostSSHTerminalView`: `--` terminator, reject `ssh://` URIs & control chars, confirmation/no default auto-connect for persisted targets, read-only warning
- [x] `S3-15` [P1 Security] Scope `NodeShellView` trusted DaemonSet settings per context & add confirmation dialog (`NodeShellView.swift`)
- [x] `S3-16` [P1 Bug] Call `client.stop()` in `PodFileTransferController.shutdown()` on dismiss (`PodFileTransferView.swift`)
- [x] `S3-17` [P1 Bug] Upload directories with mode `0o755` instead of `0o644` in `TarArchive.writeHeader` (`PodFileTransferView.swift`)
- [x] `S3-18` [P1 Bug] Clamp pre-1970 mtimes with `UInt64(max(0, ...))` in `TarArchive.writeHeader` (`PodFileTransferView.swift`)
- [x] `S3-19` [P1 Security] Fix dangling-symlink overwrite, canonical `destination`, root trailing `/`, and `0o600` temp tar files in `PodFileTransferView`
- [x] `S3-20` [P1 Performance] Move `TarArchive.create`/`extract` and chunk I/O off `@MainActor` (`PodFileTransferView.swift`)
- [x] `S3-21` [P1 Bug] Guard symlink loops, workspace escapes, and `.app`/`.bundle` package descent in `ManifestWorkspaceEntry.scan(url:)` (`ManifestWorkspaceView.swift`)
- [x] `S3-22` [P1 Performance] Stream/discard HTTP response bodies via `session.bytes(from:)` with byte cap in `HTTPBenchmarkView`
- [x] `S3-23` [P1 Bug] Reset `HelmReleaseHistorySection` state and generation on release/namespace change (`HelmReleaseHistorySection.swift`, `ResourceInspectorView.swift`)
- [x] `S3-24` [P1 Bug] Disable Close + `.interactiveDismissDisabled(isActing)`, refresh revision after mutation, drop dead `isActing` binding in `HelmReleaseInspectionView`
- [x] `S3-25` [P1 Bug] Clear `plan = nil` on `valuesYAML`/`valuesMode`/`sensitiveAcknowledged` edits and add `.interactiveDismissDisabled` in `HelmUpgradeView`
- [x] `S3-26` [P1 Bug] Clear `readabilityHandler` on EOF and attach real PTY (`openpty` + `TIOCSWINSZ`) in `HostSSHTerminalView`
- [x] `S3-27` [P1 Bug] Separate `stdout` & `stderr` pipes (fixing Grype JSON parsing) and reject directories as executables in `ImageScanView`
- [x] `S3-28` [P1 Bug] Store `K9sConfigDocument` sheet-locally to prevent overwriting previously opened file (`K9sConfigEditorView.swift`)
- [x] `S3-29` [P1 Bug] Add bounded output cap, streaming UTF-8 decoding, trailing drain, EOF handler, timeout+`SIGKILL`, and sync process ref in `K9sPluginRunnerView`
- [x] `S3-30` [P1 Bug] Return `Result` from `inspectEffectiveRBAC`, cancel/generation-guard in-flight task in `EffectiveRBACView`
- [x] `S3-31` [P1 Bug] Add `isDraining` state, `ProgressView`, and `.interactiveDismissDisabled` in `NodeDrainView`
- [x] `S3-32` [P1 Bug] Safely bracket IPv6 `::1` loopback URLs (removing `!` force-unwrap crash) in `PortForwardView` & `PortForwardListView`
- [x] `S3-33` [P1 Bug] Key exec output sinks/streams per sheet ID and surface `exec.error` messages (`TerminalSessionView.swift`, `NodeShellView.swift`, `ClusterStore.swift`)
- [x] `S3-34` [P1 Bug] Clear/scope `relationshipGraph` per resource and split outgoing vs incoming edges (`RelationshipGraphView.swift`)
- [x] `S3-35` [P1 Bug] Fix `SyntaxHighlightingEditor` undo/IME/selection preservation, cache regexes, avoid backtracking & JSON `#` corruption (`SyntaxHighlightedTextView.swift`)
- [x] `S3-36` [P1 Bug] Pre-check regular file + size before reading in `HelmRepositorySourcesView`, `HelmUpgradeView`, `ManifestWorkspaceView`
- [x] `S3-37` / `DOC-06` [P1 DeadCode] Port `createdIdentities(in:)` to `ManifestWorkspaceView`, remove dead `ManifestImportView.swift` & `importManifestBatch` (and document or add Paste YAML mode)
- [x] `S3-38` [P2 Bug] Capture target workload snapshot, trim/`Int32` validate, return `Bool`/`Result`, add `ProgressView` in `ScaleWorkloadView`
- [x] `S3-39` [P2 Bug] Set `httpMaximumConnectionsPerHost = concurrency`, fix IPv6/query URLs, accurate failure latency, clamp concurrency, separate `runError` in `HTTPBenchmarkView`
- [x] `S3-40` [P2 Security] Redact query params from `BenchmarkHistoryEntry.path`, bracket IPv6, trim whitespace in `BenchmarkHistory.swift`
- [x] `S3-41` [P2 Bug] Add `isCreating`, `ProgressView`, `updateDebugAccess`, image validation, empty-container state in `DebugContainerView`
- [x] `S3-42` [P2 Bug] Disable check on disconnected/invalid namespace, cancel tasks, case-insensitive GVR dedup, expand cluster-scoped list in `AccessCheckView`
- [x] `S3-43` [P2 Bug] Gate `canInspect`, remove dead code, wrap verb pills, fix literal backticks in `EffectiveRBACView`
- [x] `S3-44` [P2 Bug] Fix `updateAttachAccess()`, warn on PID 1 `SIGINT`, confirm live close, validate `shellProgram` in `TerminalSessionView`
- [x] `S3-45` [P2 Bug] Capture bounded `exec.stderr`, cancellation/timeout `waitForClose`, upload overwrite confirmation, strip `./`, include `ephemeralContainers` in `PodFileTransferView`
- [x] `S3-46` [P2 Bug] Track source identity on `ActivePortForward`, allow multiple forwards, prefill container/service ports, inline validation in `PortForwardView`
- [x] `S3-47` [P2 Bug] Pass live `ActivePortForward.ID` instead of stale snapshot to `HTTPBenchmarkView` (`PortForwardListView.swift`)
- [x] `S3-48` [P2 Bug] Replace smart-quote `TextEditor` with `SyntaxHighlightingEditor`, surface error visibly, 1 MiB check, refresh parent in `HelmUpgradeView`
- [x] `S3-49` [P2 Bug] Reload `HelmReleaseHistorySection` after sheet mutation and share `CoreClient` across Helm views
- [x] `S3-50` [P2 Bug] Plain text for `NOTES.txt`, concealed pasteboard copy, Retry button in `HelmReleaseInspectionView`
- [x] `S3-51` [P2 Bug] Clear stale `inspection`/`filename` on failed file selection in `HelmRepositorySourcesView`
- [x] `S3-52` [P2 Bug] Accurate SSH status (`Connecting…`), FIFO output delivery, `try? close()`, `.interactiveDismissDisabled` in `HostSSHTerminalView`
- [x] `S3-53` [P2 Bug] Disable smart dashes, cache `configuration`, live resource hydration, `SIGKILL` escalation, EOF handler, `.interactiveDismissDisabled` in `ImageScanView`
- [x] `S3-54` [P2 Bug] Redact path, load-error/reload UI, `plugins.yaml` warning, `.interactiveDismissDisabled` in `K9sConfigEditorView`
- [x] `S3-55` [P2 Bug] Load-error/retry, dirty-edit reload confirm, no-op Apply disable, structured `.task`, read-only editor, `.interactiveDismissDisabled` in `ManifestEditorView`
- [x] `S3-56` [P2 Bug] Reset/disable sidebar post-apply, dismiss on Follow Result, `.interactiveDismissDisabled` in `ManifestWorkspaceView`
- [x] `S3-57` [P2 Bug] Add `.diff` language mode, accurate empty-state copy, `.labelsHidden()` accessibility label in `ManifestDiffView`
- [x] `S3-58` [P2 Bug] Live node status, read-only/RBAC explanation, clear stale `nodeDrainResult` in `NodeDrainView`
- [x] `S3-59` [P2 Bug] DNS-1123 namespace validation, `ProgressView` + disabled inputs while resolving, task cancel, `shellProgram` validation in `NodeShellView`
- [x] `S3-60` [P2 Bug] Update `lastRefresh` on success only, `style: .relative`, `isOpening` guard, enumerated warnings, inline error in `RelationshipGraphView`
- [x] `S3-61` [P2 Bug] Fix Return-key conflict in saved query name field, `isApplying` guard, overwrite hint in `ResourceSelectorsView`
- [x] `S3-62` [P2 Bug] Fix `SyntaxHighlightedTextView`/`SyntaxHighlightingEditor` `updateNSView`, `isHorizontallyResizable`, `typingAttributes`, `dismantleNSView`
- [x] `S3-63` [P2 Bug] Fix `$RESOURCE`/`$RESOURCE_NAME` semantics and surface `background` metadata in `K9sPluginRunnerView`
- [x] `S3-64` [P2 Bug] Replace blocking `NSOpenPanel`/`NSSavePanel.runModal()` with async `.begin()` / SwiftUI importers
- [x] `S3-65` [P2 Accessibility] Add `.keyboardShortcut(.cancelAction)` on Close/Cancel across operational sheets
- [x] `S3-66` [P2 Accessibility] Add VoiceOver labels/hints, increased-contrast adaptation, shape+color chart states across operational views
- [x] `S3-68` [P2 Bug] Use read-only `SyntaxHighlightedTextView` in `ManifestWorkspaceView`
- [x] `S3-69..S3-82` [P3 Polish/DeadCode/Refactor] Remove dead `@Bindable store` (`NodeDrainView`), shadowed `[weak process]` (`HostSSHTerminalView`), inverted guard, stale Helm comments, `context.namespace!` force unwraps, `.glassProminent` outlier, Clear history confirm, `https://` default + Copy feedback, SSH persistence opt-in, `HelmReleaseHistorySection` cancel suppression, explicit `Cancel` buttons, `FeatureLimits` constants, `Task.sleep(for:)`
- [x] `S3-67` [P2 Refactor] Extract shared `ExecTerminalSheetView`, `PortForwardActionBar`, `ActiveContextSheetHeader`, `BenchmarkMetrics`

---

## Wave 6 — CI/CD, Scripts, Packaging, Tooling & Test Harnesses

- [x] `CI-01` [P0 CI-CD/Security] Replace `pull_request_target` with trusted default-branch `workflow_run` workflow in `.github/workflows/dependabot-automerge.yml` (verifying author, origin, base, exact head SHA, verified commits, signed `updated-dependencies:` trailer, both required checks; no `gh pr review --approve`)
- [x] `CI-02` [P0 Security] Fix Ruby `Dir.home` -> `Etc.getpwuid(Process.uid)&.dir` real-account `~/.kube` bypass across `package-preview.sh`, `qualify-preview-archive.sh`, `test-macos-ui-harness.sh`, `test-onboarding-recovery.sh`, `kind-guard.rb` (plus negative tests)
- [x] `CI-03` [P0 CI-CD] Add Dependabot `ignore` for `k8s.io/* >= 0.38.0` until Helm implements `DeleteWithResult` (`.github/dependabot.yml`)
- [x] `CI-04` [P1 Tooling] Bump `golangci-lint` in `mise.toml` to Go 1.27-compatible release and wire into `tasks.lint` (or verify available version)
- [x] `CI-05` [P1 Security] Pin GitHub SSH host key instead of `ssh-keyscan`, check `HOMEBREW_TAP_DEPLOY_KEY` non-empty, quote `$keyfile` in `.github/workflows/release.yml`
- [x] `CI-06` [P1 Security] Store `APPLE_APP_PASSWORD` in temp keychain (not CLI argv), add `xcrun stapler validate`, set `security default-keychain` safely (`Scripts/notarize.sh`, `.github/workflows/release.yml`)
- [x] `CI-07` [P1 Packaging] Guard `update-homebrew` against prerelease tags, refresh release notes on existing-tag re-upload, conditionalize cask `caveats` when `NOTARIZED=true` (`release.yml`, `packaging/homebrew/k9k.rb.tmpl`)
- [x] `CI-08` [P1 CI-CD] `chmod +x Scripts/test-port-forward-retry.sh`, add `test-namespace-favorites-menu` & `test-archive-app` to `mise.toml`, use dynamic `$(uname -m)` + isolated env, add `-race` to `mise.toml` `tasks.test-go`
- [x] `CI-09` [P1 Bug] Standardize `trap cleanup EXIT` + explicit `exit 129/130/143` signal traps across 18 scripts and `ci.yml`
- [x] `CI-10` [P1 CI-CD] Align `release.yml` `test` job with `ci.yml` (`check-go-format.sh`, isolated `-race`, `go vet`) and add SBOM generation (`DOC-04b`)
- [x] `CI-11` [P2 Security] Pin all GitHub Actions to 40-char commit SHAs with version comments across all 4 workflows
- [x] `CI-12` [P2 Security] Fail closed on missing `.sha256` in `package-preview.sh --verify-archive`, scope `umask 077`, delegate zip creation to `archive-app.sh`, add `--` to `grep -Fq`
- [x] `CI-13` [P2 Security] Avoid `--token=` CLI argv in `Scripts/kind-seed.sh` (write persona tokens via Ruby YAML from env/stdin)
- [x] `CI-14` / `DOC-24` [P2 Packaging] Clean `K9k.xcodeproj/project.pbxproj` (`README.md`/`LICENSE` broken `..` refs, `ORGANIZATIONNAME`, `knownRegions`, `IPHONEOS_DEPLOYMENT_TARGET`, `TARGETED_DEVICE_FAMILY`, `ENABLE_USER_SELECTED_FILES`, `REGISTER_APP_GROUPS`, `MARKETING_VERSION = 0.2.2`, remove `SampleCode.xcconfig` & `.xcodesamplecode.plist`)
- [x] `S1-22` [P1 ProjectConfig] Add `k9k-core` bundle build check or clear note and check XCTest target feasibility (`K9k.xcodeproj`)
- [x] `CI-15` [P2 Packaging] Strip bundled `k9k-core` (`-ldflags "-s -w"` in Release), port `minos`/`/Users/` leak checks to `package-release.sh`, bundle `LICENSE`/`NOTICE.md`/`THIRD_PARTY_NOTICES.md`/`APPLE_SAMPLE_LICENSE.txt`, add `--identifier com.k9k.app.k9k-core` in `build-app.sh`
- [x] `CI-16` / `DOC-15` [P2 CI-CD] Add `zola check` / `zola build` on PRs in `ci.yml`/`docs.yml`; set `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`; add `timeout-minutes` on all jobs
- [x] `CI-17` [P2 Bug] Fix `SC2046` unquoted `$(find ...)` in `Scripts/check-go-format.sh` and `mise.toml` `tasks.format`
- [x] `CI-18` [P2 Security] Reject symlinked parent directories in `test-macos-ui-harness.sh` and `test-onboarding-recovery.sh`
- [x] `CI-19` [P2 Bug] Patch `sample-widget` status via `--subresource=status` in `kind-seed.sh`; add headless `Service/database` in `TestCluster/fixtures.yaml`
- [x] `DOC-03` [P0 ContractDrift] Fix `Scripts/kind-smoke-driver.rb` & `Scripts/kind-tooling-test.sh` RBAC warning assertions to match `"Permission denied listing RoleBindings/ClusterRoleBindings"`
- [x] `CI-20` [P2 TestGap] Add `Backend/internal/kube/helm_test.go`, `Backend/internal/config` coverage, and Swift regression tests (`LogTailTests` / `LogStreamReloadTests` salvaged from WIP branches!)
- [x] `CI-22` [P3 Tooling] Fix all 29 ShellCheck warnings (`SC1007`, `SC2046`, `SC2034`, `SC2012`, `SC2016`) across `Scripts/*.sh`
- [x] `CI-23` [P3 DeadCode] Remove unused `gofumpt`/`jq`/`yq` from `mise.toml`, redundant `sh -n` in `check-tooling.sh`, validate `dependabot.yml` & `ISSUE_TEMPLATE/*.yml`, create `$smoke_dir/.config` in `build-app.sh`
- [x] `CI-24` [P3 Tooling] Standardize `-swift-version 6`, `-sdk`, `-target "${arch}-apple-macos${K9K_MACOSX_DEPLOYMENT_TARGET:-26.0}"` across all 8 Swift test scripts
- [x] `CI-25` [P3 Refactor] Extract shared `Scripts/lib/path-guard.rb` (and optionally `swift-harness-env.sh`)
- [x] `CI-26` [P3 Bug] Fix `archive-app.sh` `diff -rq --no-dereference`, `PULL_REQUEST_TEMPLATE.md` (`mise run check`), `core.quotePath=false` in `ci.yml`

---

## Wave 7 — Documentation, Site Sync, Parity & Final Verification Sweep

- [x] `DOC-04c` [P0 ReleaseReadiness] Lead `README.md` Install with build-from-source until Developer ID notarization is configured
- [x] `DOC-06` [P1 DocDrift] Align pasted-YAML claims in `README.md`, `usage.md`, `IPC_PROTOCOL.md` with actual `ManifestWorkspaceView` capabilities (or implement Paste YAML mode)
- [x] `DOC-08` [P1 ContractDrift] Document all 22 error codes, 12 categories, and all 56+ canonical op contracts (plus `DOC-09` `node.drain.force`, `DOC-23b` schemas) in `Docs/IPC_PROTOCOL.md` & `Docs/site/content/ipc-protocol.md`
- [x] `DOC-11` [P1 DocDrift] Fix all 6 contradictions in `Docs/SIGNING_AND_NOTARIZATION.md`
- [x] `DOC-12` [P1 DocDrift] Update `THIRD_PARTY_NOTICES.md` (Helm `v3.22.2`, `k8s.io/metrics`, `go.yaml.in/yaml/v3`, `sigs.k8s.io/yaml`, `swift-argument-parser`, K9s CronJob attribution) & `NOTICE.md`
- [x] `DOC-13` [P1 DocDrift] Update stale `k8s.io/*` & Helm versions across all 5 core docs and reconcile `K9K-DOC-024`
- [x] `DOC-14` [P1 ParityGap] Update `Docs/K9S_PARITY.md` & `Docs/site/content/parity.md` with every feature shipped across Waves 1–6
- [x] `DOC-16b` [P1 ProjectManagement] Reconcile contradictory statuses and CI harness lists in `Docs/RELEASE_AUDIT.md`
- [x] `DOC-17` [P2 DocDrift] Synchronize `Docs/*.md` and `Docs/site/content/*.md`; publish missing operational guides on site or link clearly
- [x] `DOC-18` [P2 DocDrift] Sync `README.md` Helm/Deployments/Rollback text with `usage.md`; add `jumps` to `Docs/site/templates/index.html`
- [x] `DOC-19` [P2 DocDrift] Sync `Docs/site/content/usage.md` shortcuts with all 18+ rows in `WorkspaceCommandRouter.shortcutSections`
- [x] `DOC-20` [P2 DocDrift] Update `Docs/ACCESSIBILITY_AND_DIAGNOSTICS.md` (remove resolved Reduce Motion note, add 25+ missing `accessibilityIdentifier`s, fix `RecoveryModels.swift` attribution)
- [x] `DOC-21` [P2 ContractDrift] Align `RelationshipGraphView` `autoRefreshEnabled = false` (opt-in) with docs
- [x] `DOC-24b` [P2 DocDrift] Update `CONTRIBUTING.md` to recommend `mise run check`
- [x] `DOC-25` [P3 DeadDoc] Remove orphaned `Documentation/Media/k9k-raw-json.jpeg` and `Documentation/Media/k9k-workload-inspector.jpeg`
- [x] `DOC-26` [P3 DocDrift] Replace raw HTML relative link in `Docs/site/content/safety.md` with Zola-checked link
- [x] `DOC-27` [P3 DocDrift] Fix `sanitizeParseError` rune/byte precision, env overrides in `ARCHITECTURE.md`, `k9k-logs-denied` fixture summary, `0.2.2` examples in `SIGNING_AND_NOTARIZATION.md`

---

## Owner-Only External Actions (Cannot Be Modified Locally)

These require account credentials, repository admin privileges, or explicit owner approval:

1. **`DOC-04a` — Apple Developer ID & Notarization Secrets:** Provision `DEVELOPER_ID_CERT_P12`, `DEVELOPER_ID_CERT_PASSWORD`, `DEVELOPER_ID_APPLICATION`, `APPLE_ID`, `APPLE_TEAM_ID`, and `APPLE_APP_PASSWORD` in GitHub Actions secrets, then run a `publish: false` release dry-run.
2. ~~**`CI-01b` — GitHub Ruleset `29962710` (`standard-review`):**~~ **Done (2026-12-30)** — Removed `actor_id: 41898282` (`github-actions[bot]`) from `bypass_actors` via GitHub API.
3. ~~**`CI-01c` / `CI-03b` — Open Remote PRs:**~~ **Done in rollout PR** — Closing superseded PR #55 (`ci/dependabot-trigger`) and PR #62 (`k8s.io/* v0.38.0`).
4. ~~**`CI-21` / `CI-27` — Branch & Worktree Cleanup:**~~ **Done in rollout PR** — Pruning dead worktrees, superseded local branches, and remote `origin/fix/palette-during-switch`.
5. **`DOC-14` Deferred / Large-Scope Product Decisions:**
   - `K9K-SEC-021`: Intentional Secret reveal workflow policy (basic per-resource reveal gate added in Wave 4/5; evaluate TTL/Touch ID/audit logging).
   - `K9K-HELM-023`: Remote Helm/OCI repository network policy & credential store design, plus `ConfigMap` storage driver support.
   - `K9K-MAN-013`: Bounded local `kustomize` integration (embedded `sigs.k8s.io/kustomize/api` vs external binary).
   - `K9K-LOG-015`: Multi-container merged Pod log streaming UX & backend multiplexing.
   - `K9K-APP-025`: Independent per-window `ClusterStore` state for `New Cluster Window` (`⇧⌘N`).
   - `K9K-NAV-014`: Aggregate Workloads route and direct "Show Pods" jumps.
   - `K9K-UI-010` / `K9K-OPS-022` / `K9K-REN-027`: Toolbar overflow reorganization, bulk completed/failed Pod cleanup, executable `hotkeys.yaml`, and remaining K9s custom renderers.
   - `K9K-A11Y-019` / `K9K-UI-011` / `K9K-QA-017`: Live macOS GUI VoiceOver / AX verification pass across Accent Colors and decision on XCTest target vs isolated shell harnesses.
