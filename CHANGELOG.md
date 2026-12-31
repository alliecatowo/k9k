# Changelog

All notable changes to K9k are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and releases use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Published `Docs/site/content/signing.md` (weight `40`) documenting local ad-hoc previews versus Developer ID signed/notarized releases with Zola-checked internal links.
- Shared offline path-safety and real-account `~/.kube` guard library (`Scripts/lib/path-guard.rb`) using `Etc.getpwuid(Process.uid)&.dir` and uncollapsed `File.lstat` symlink traversal checks.
- Wave 6 CI/CD & packaging improvements: Go dependency SBOM artifact generation (`dist/k9k-<version>-go-sbom.json`) in `release.yml`, PR `zola check`/`build` validation in `docs.yml`, `Bundle k9k-core helper` Xcode shell script phase (`K9k.xcodeproj/project.pbxproj`), unsigned/notarized cask caveat markers (`packaging/homebrew/k9k.rb.tmpl`), `mise.toml` tasks for all Swift test suites, and headless `Service/database` fixture (`TestCluster/fixtures.yaml`).
- Wave 5 operational view regression suites (`Scripts/test-wave5-part1.sh`, `IntegrationTests/Wave5Part1Tests.swift`, `Scripts/test-wave5-part2.sh`, `IntegrationTests/Wave5Part2Tests.swift`).
- Shared operational foundations: `FeatureLimits`, `BoundedFileReader`, `TerminalValidators` (`ExecShellValidator`, `HostSSHValidator`), `SensitivePasteboard`, `PortForwardActionBar`, `ActiveContextSheetHeader`, `ExecTerminalSheetView`, `BenchmarkMetrics`, `OCIImageReferenceValidator`, `ScaleReplicaValidator`, and `RelationshipDirectionFilter`.
- Wave 4 SwiftUI core view tests (`Scripts/test-wave4-views.sh`, `IntegrationTests/Wave4ViewsTests.swift`) and salvaged debounced log-reload tests (`Scripts/test-log-stream-reload.sh`, `IntegrationTests/LogStreamReloadTests.swift`).
- `ResourceStatusStyle` concrete non-type-erased table cells (`ResourceBrowserCell`, `ResourceNameCell`, `ResourceStatusCell`, `ResourceValueCell`), `K9sColumnSortComparator`, `KubernetesQuantityParser`, `LogStreamReloadScheduler`, `LogLineBuffer`, and `NavigationHelpView` search bar with `⌘G`/`⇧⌘G` log match navigation docs.
- Wave 3 Swift core regression suite (`Scripts/test-wave3-core.sh`, `IntegrationTests/Wave3CoreTests.swift`) covering disposable isolation, `JSONValue.intValue`, null `usedBy`, POSIX CSV export, `ImageScanPreferences` secret refusal, `K9sViewColumns` DaemonSet paths & limits, `SensitiveMetadataRedactor`, Node Drain RBAC group, Manifest access wiring, pagination deduplication, watch stability reset, `exec.error` diagnostics, Service port-forward resolution, CronJob result decoding, saved query caps, deterministic custom jumps, and context rename/delete migrations.
- Master audit inventory ([Docs/MASTER_AUDIT_INVENTORY.md](Docs/MASTER_AUDIT_INVENTORY.md)), `CHANGELOG.md`, and `ROADMAP.md` tracking all verified findings and parity milestones.
- Typed protocol constants (`Backend/internal/protocol/operations.go`) for canonical IPC operations, stream events, error codes, and error categories.
- `protocol.FailureWithDetails` helper normalizing nil/empty errors and carrying structured details through `Error.MarshalJSON`.
- Support for loading optional K9s plugin files from `<config-dir>/plugins/*.yaml` and parsing `inputs`, `overwriteOutput`, and `pipes` (defaulting `confirm: true` when `inputs` are configured).
- `events.watch` live event streaming (`events.k8s.io/v1` preferred with `core/v1` fallback).
- `portforward.resolveService` bounded backend Service-to-Pod forward target resolver.
- Optional `expectedUID` and `expectedResourceVersion` preconditions on `resource.delete`, `resource.patch`, and `resource.scale`.
- Backwards-compatible `includeWarnings: true` option on `discovery.list` returning partial API group discovery warnings alongside discovered resources.
- Structured `ErrorDetails` across Helm, Manifest, CRUD, workload, effective RBAC, and relationships IPC routes.

### Security
- Wave 6 CI/CD, script, and packaging hardening: replaced `pull_request_target` with trusted `workflow_run` in `.github/workflows/dependabot-automerge.yml` (verified commits, signed `updated-dependencies:` YAML trailer, required check validation, no self-approval); pinned all GitHub Actions across all 4 workflows to 40-char commit SHAs; added Dependabot `ignore` for `k8s.io/* >= 0.38.0` until Helm implements `DeleteWithResult`; pinned GitHub's ed25519 SSH host key and enforced non-empty `HOMEBREW_TAP_DEPLOY_KEY` and downgrade guards in `release.yml`; stored `APPLE_APP_PASSWORD` in an ephemeral keychain via PTY stdin prompt (never CLI argv) with `xcrun stapler validate` in `Scripts/notarize.sh`; fixed Ruby `Dir.home` real-account `~/.kube` bypass and uncollapsed symlinked parent directory traversal across `kind-guard.rb`, `package-preview.sh`, `qualify-preview-archive.sh`, `test-macos-ui-harness.sh`, and `test-onboarding-recovery.sh` via `Scripts/lib/path-guard.rb` (with negative tests); failed closed on missing `.sha256` sidecars in `package-preview.sh --verify-archive`; injected short-lived Kind persona tokens via `ENV` and Ruby YAML in `Scripts/kind-seed.sh` instead of `--token=`; added `-ldflags "-s -w"` helper stripping in Release builds, `/Users/` leak and `minos` checks in `package-release.sh`, and bundled `LICENSE`/`NOTICE.md`/`THIRD_PARTY_NOTICES.md`/`APPLE_SAMPLE_LICENSE.txt` with `--identifier com.k9k.app.k9k-core`.
- Wave 5 operational view hardening: filtered `ManifestWorkspaceView` removal strictly to `created == true` items with symlink/cycle/escape/package-safe scanning and `BoundedFileReader`; eliminated double-interpretation shell injection in `K9sPluginRunnerView` via direct `Process` execution with injected `NAME`/`NAMESPACE`/`RESOURCE_NAME`/`CONTEXT`/`CLUSTER`/`KUBECONFIG` environment variables and Read-only/Disposable-only blocks; blocked HTTP redirects (SSRF) and stripped query strings from `BenchmarkHistoryStore`; hardened `PodFileTransferView` (`--` tar operand, leading-`-`/control-char rejection, `0o755` dir mode, `0o600` temp archives, `lstat` + `O_CREAT|O_EXCL|O_NOFOLLOW` extraction, upload overwrite confirmation); gated `Secret` manifests/diffs behind explicit acknowledgement and concealed pasteboard flags; added `OCIImageReferenceValidator` blocking `file:`/`dir:`/`sbom:`/`docker-archive:` in `ImageScanView` and `DebugContainerView`; hardened `HostSSHTerminalView` (`--`, URI/control-char rejection, opt-in target persistence, confirmation dialog, Read-only warning); enforced Read-only Mode and confirmation dialogs across `ScaleWorkloadView` (destructive on scale-to-0), `NodeShellView` (per-context prefs), `NodeDrainView`, `DebugContainerView`, `TerminalSessionView`, `PortForwardView`, `PortForwardListView`, `K9sConfigEditorView` (`plugins.yaml` warning), and Helm views.
- Wave 4 SwiftUI core view hardening: redacted `Secret` payloads and sensitive annotations (`last-applied-configuration`) behind an explicit reveal gate in `ResourceInspectorView` (never cached in `rawJSONCache`), excluded raw `Secret` data from `ResourceBrowserView` JSON export via a lean DTO, redacted diagnostic/error text across `KubeconfigContextManagerView`, `PulseView` (UI & JSON export), and `ResourceInspectorView` (`deleteAccess.reason`), disabled `Port Forward…` and Settings K9s config `Edit` in Read-only Mode, disabled `K9s Plugins` menu in Read-only and Disposable-only modes, snapshotted target identity/count in destructive confirmation dialogs (and added `Uncordon` confirmation), and disabled `"Connect"` on blocked disposable contexts.
- Wave 3 Swift core hardening: gated `K9K_CORE_PATH` behind `#if DEBUG || K9K_ALLOW_HELPER_OVERRIDE` with executable regular-file checks, allowlist environment scrubbing in disposable-only mode, `CoreProcessReaper` + `CoreClient.deinit`, `SIGPIPE` ignore / `F_SETNOSIGPIPE` / serial write queue, APFS case-insensitive & `/System/Volumes/Data` firmlink isolation with fail-closed symlink hop limit, OSC 8 `http`/`https` scheme filter and safe OSC 52 UTF-8 check, `ImageScanPreferences` inline-secret refusal & non-directory executable validation, unified precompiled `SensitiveMetadataRedactor`, and disabled window frame autosave / restorable state in disposable-only mode.
- Recursively sanitize `Error.Details` string values in `protocol.Error.MarshalJSON`.
- Hardened `protocol.SanitizeErrorMessage` against escaped-quote JSON secrets, compound underscore/camelCase keys, JSON array values, multiline/truncated quoted values, `[REDACTED]`-prefix bypasses, quoted/Digest/custom-scheme auth headers, `Cookie`/`Set-Cookie` headers, JWE/whitespace-header JWTs, encrypted truncated PEM keys (`Proc-Type:`/`DEK-Info:`), preceding-character and sub-delim URL credentials, `/System/Volumes/Data/Users/...` APFS firmlinks, case-variant static paths, `file://localhost/`, and quadratic unclosed-PEM DoS.
- Hardened `internal/config` disposable-only isolation with `os.SameFile` ancestor checks, macOS `/System/Volumes/Data` normalization, Unicode NFC/NFD normalization, fail-closed symlink resolution, incremental `..` handling, bounded regular-file reads across all `Load*` helpers, and `os.OpenRoot`-pinned file access.
- Serialized concurrent `SaveDocument` writes with per-path mutex + advisory `flock` and added `Sync()` durability before atomic rename.
- Sanitized stderr output in `k9k-core serve`.
- Disposable-only kubeconfig isolation hardened against APFS case-insensitivity, `/System/Volumes/Data` firmlinks, dangling symlinks, empty-keyed `AuthInfo` credentials, pre-`ClientConfig` checks, and environment proxy routing (`restConfig.Proxy` forced to `(nil, nil)`).
- Executed `policy.readOnly` synchronously in `k9k-core`, cancelled active `exec`/`attach`/`portforward` streams when entering read-only mode, and added `helm.upgrade.plan`, `exec.stdin`, `exec.stdin.close`, and `exec.resize` to `protectedReadOnlyOperation`.
- Hardened Helm chart archive extraction (top-level root stripping, gzip `LimitReader`, entry count cap, duplicate/NUL/symlink/traversal rejection), bound `helmUpgradeDigest` to active context with length-prefixed framing and constant-time comparison, validated `helm.sh/release.v1` Secret type and payload version, pre-bounded base64 decode sizes, and rejected query/fragment repository URLs.
- Redacted sensitive values across kubeconfig diagnostics, effective RBAC warnings, watch error events, `CheckAccess`, and `Cluster.reload` paths.

### Fixed
- Wave 7 documentation, parity, and cleanup sweep: defaulted `RelationshipGraphView.autoRefreshEnabled` to `false` (opt-in 20s refresh matching docs); removed orphaned `Documentation/Media/k9k-raw-json.jpeg` and `k9k-workload-inspector.jpeg`; updated `README.md` (build-from-source Install lead, accurate Helm/Deployments/Rollback workflows, removed pasted-YAML claim), `CONTRIBUTING.md` (`mise run check`), `NOTICE.md`, and `THIRD_PARTY_NOTICES.md` (Helm `v3.22.2`, `k8s.io/metrics`, `sigs.k8s.io/yaml`, `go.yaml.in/yaml/v3`, `golang.org/x/text`, `swift-argument-parser`, K9s CronJob attribution); reconciled all 6 contradictions in `Docs/SIGNING_AND_NOTARIZATION.md`, all 19 shortcuts and missing `accessibilityIdentifier`s in `Docs/ACCESSIBILITY_AND_DIAGNOSTICS.md`, and ticket statuses/CI lists in `Docs/RELEASE_AUDIT.md`; synchronized `Docs/IPC_PROTOCOL.md` & `Docs/site/content/ipc-protocol.md` (58 ops, 23 events, 23 error codes, 12 detail categories, `node.drain.force`, `created: true` removal invariant), `Docs/ARCHITECTURE.md` & `Docs/site/content/architecture.md`, and `Docs/K9S_PARITY.md` & `Docs/site/content/parity.md`; updated `Docs/site/content/{usage,safety,getting-started}.md` (replacing raw HTML link with Zola-checked `@/` links) and `Docs/site/templates/index.html` (`jumps`).
- Wave 6 CI/CD, scripts, packaging, and Xcode fixes: cleaned broken `..` refs, sample files (`SampleCode.xcconfig`, `.xcodesamplecode.plist`), multi-platform keys, and `MARKETING_VERSION = 0.2.2` in `K9k.xcodeproj/project.pbxproj`; replaced deprecated `Text` `+` concatenation in `EffectiveRBACView.swift` with interpolation; patched `sample-widget` status via `--subresource=status` in `Scripts/kind-seed.sh` and aligned `kind-smoke-driver.rb`/`kind-tooling-test.sh` RBAC warning assertions; fixed `Scripts/check-go-format.sh` (`SC2046`), `Scripts/archive-app.sh` (`diff -rq --no-dereference`), `Scripts/package-preview.sh` (scoped `umask 077`, `archive-app.sh` delegation), `Scripts/build-app.sh` (`$smoke_dir/.config`), `mise.toml` (`golangci-lint 2.16.0`, isolated `-race` tests, `-exec gofmt`), `.github/PULL_REQUEST_TEMPLATE.md` (`mise run check`), `ci.yml` (`core.quotePath=false`, full Swift suite, `chmod +x test-port-forward-retry.sh`), and `check-tooling.sh` (ShellCheck, `Scripts/lib/*.rb`, cask unsigned/notarized checks, `dependabot.yml` & `ISSUE_TEMPLATE/*.yml`); standardized `EXIT`/`129`/`130`/`143` traps, `-swift-version 6` / `-sdk` / `-target` flags across all 13 Swift test scripts, and resolved all ShellCheck warnings across `Scripts/*.sh`.
- Wave 5 operational view fixes: sheet-local `manifestEditAccess` unblocking `ManifestEditorView` **Apply…**; linear-time backtracking-free `SyntaxHighlighter` (`.json`/`.yaml`/`.diff`/`.plain`, in-place attributes preserving undo/IME/selection, 256 KiB cap); `PodFileTransferController.shutdown()` helper cleanup, pre-1970 mtime clamping, off-`@MainActor` `DownloadArchiveWriter`, and bounded `exec.stderr` capture; IPv6 `::1` loopback URL bracketing and TLS scheme inference across `PortForwardBinding`, `PortForwardActionBar`, and `HTTPBenchmarkView` (with `session.bytes` body cap, live `forwardID`, concurrency setting, actual error latency, and shape+color chart marks); real `openpty`/`TIOCSWINSZ` PTY, EOF handler clearing, and accurate `"Connecting…"` status in `HostSSHTerminalView`; multi-window session-scoped exec streams in `ClusterStore`; split `stdout`/`stderr` pipes, `SIGKILL` timeout escalation, and live resource hydration in `ImageScanView`; shared `CoreClient`, release-change resets, live revision refresh, `.plain` `NOTES.txt`, smart-quote-free YAML values editor, and stale-plan clearing across Helm views; `inspectEffectiveRBACResult`, directed `RelationshipDirectionFilter` edges, `AccessCheckView` subresource presets & case-insensitive GVR dedup, `ResourceSelectorsView` Return-key & `isApplying` fixes, async file panels, Escape shortcuts, explicit Cancel buttons, and contrast-aware styling.
- Wave 4 SwiftUI core view fixes: **Issue #35** Pink/Blue/Graphite contrast-aware focused & inactive selection legibility in `ResourceBrowserView`, interactive `TableColumn` sorting backed by `K9sViewColumn.compare`, right-click context menu `Delete…`/`Copy Name` targeting the clicked selection, `LogStreamView` (`follow: !previous`, `loadedContainerID`, `LogStreamReloadScheduler`, `closeLogs(ifMatching:)`, wrapping scroll axis, 50ms/128-line batching & incremental filtering, `⌘J` tail / filter-clear scroll-to-latest, inline errors, VoiceOver match announcements), `PulseView` (`KubernetesQuantityParser`, structured `.task` polling, `"—"` unavailable nodes, `Retry`/`Check Access…`, inline errors), `CommandPaletteView` (`isBusy`/`isSwitchingContext` gating, per-category empty-query budgets prioritizing contextual navigation, exact/prefix/substring ranking, single `computeMatches()`, no duplicate Return submit, no-op active context re-select), `KubeconfigContextManagerView` (rename trim/collision/disabled/snapshot, free-text DNS-1123 Duplicate namespace, silent `preInspectContexts`, cache invalidation, inline errors), `NavigationHelpView` (immediate dismiss before opening recents, disabled when disconnected/switching), `RolloutHistorySection` (immutable target snapshot, `!revision.active` guard, `liveResource.kind` attribution, rail geometry), `ResourceInspectorView` (stable collision-safe `ForEach` keys across all 11 loops, rollout/DaemonSet/ConfigMap `binaryData`/Events backoff fixes), and `K9kRootView` (`ResourceSheet` item snapshots, `contextSessionGeneration` resets, single-resource menu gating, namespace reload guards).
- Wave 3 Swift core fixes: safe `JSONValue.intValue` (`Int(exactly:)`), `KubeconfigReference` null `usedBy`, `updateNodeDrainAccess` core (`""`) API group, `ManifestEditorView` / `applyManifest` `updateManifestAccess` wiring, `appendResourcePage` deduplication & `uniquingKeysWith:` index builds, `resource.watch.{started,event,error}` handling & stability-based reconnect reset, `CoreClient` FIFO `AsyncStream` chunk reader with `Darwin.read` and EOF clearing, synchronized policy/kubeconfig/context generation loops, `contextIndependentOperations` additions, `cancel(streamID:)` stopped-helper guard, `renameKubeContext`/`deleteKubeContext` session/query migration, `contextGeneration` & `isSelectingContext` guards across `connect`/`reloadKubeconfig`/mutations, `exec.error` diagnostics, `portforward.resolveService` integration, immediate `retryPortForward`, `openLogs` completion/bounds guards, `PulseHistoryExporter` POSIX CSV formatting, `WindowScreenshotExporter` `CGWindowID(exactly:)`, `WindowSizeConfigurator` attach/screen observers, `K9sViewColumns` DaemonSet paths/`isFinite`/float/256-char/32-col fixes, single-pass `resolvedJumpValue`, per-window `WorkspaceCommandRouter` & `⌘R` log refresh routing, and unique `Identifiable.id` values.
- Strict validation in `View.Sort()` (wired into `ParseViews`), deterministic duplicate trimmed-key rejection across K9s config parsers, `isPluginNode` value-kind checks, YAML alias/merge and `!!bool` arg support, non-empty field checks for aliases/hotkeys/views/plugins, trimmed `directory`, XDG relative `XDG_CONFIG_HOME` handling, fail-closed `validateDocument` default, and `ParseJumps` source/target error messages.
- `k9k-core serve -h <extra>` error wording, `usageText` synopsis clarity, and stdout write error propagation in `cmd/k9k-core`.
- `execInput.CloseInput` drains queued chunks before emitting EOF on `exec.stdin.close`; token-guarded `exec` session cleanup prevents stale exits from evicting reattached terminals.
- Eliminated `Server.Run` `WaitGroup` shutdown race, bounded concurrent RPCs (semaphore 64), enforced FIFO ordering for `context.select`/`kubeconfig.reload` with target pre-validation, and routed `writeFailure` through `protocol.FailureWithDetails` with marshal/EPIPE handling.
- Fixed `EffectiveRBAC` cross-namespace `RoleBinding` fallback, `system:serviceaccount:` user subject matching, and `APIGroup` checks.
- Fixed `RollbackDeployment` (`pod-template-hash` stripping, UID check, `Spec.Replicas`, `ResourceActionError`), `DrainNode` (skipping completed Pods and checking `owner.Controller`), `RolloutHistory` selector filtering, and `TriggerCronJob` naming.
- Bounded log stream lines (512 KiB), Helm plan notes (1 MiB), and manifest diff values (64 KiB); paginated `helmHistory` with `owner=helm,name=<release>` selector and `Namespace` metadata; fixed `helmInspect` `Age` and rejected `"unknown"` release status.
- Fixed `startWatch` (`context.AfterFunc`, column projection validation, explicit `watch.Error` events), `startPortForward` duplicate response and SPDY context cancellation, `KubeconfigReference.UsedBy` non-nil serialization, serialized kubeconfig mutations, `relationships.go` (`matchExpressions`, PVC/Service dedup, `ref:`/`uid:` reconciliation, cluster-scoped owners, `Pod.spec.nodeName`, `Ingress` TLS), manifest comment-only YAML and error classification, object-level metrics 404 vs missing API, `errors.go` EOF/HTTP status matching, unified `api.Summarize`, and dead stream/relationship helper removal.

### Changed
- Removed dead `K9k/Features/ManifestImportView.swift` (superseded by `ManifestWorkspaceView`).
- Extracted `SettingsView`, `WrappingHStackLayout`, `CustomNamespaceSheet`, `ResourceStatusStyle`, `LogStreamReload`, `LogStreamTail`, and `KubernetesQuantityParser` from monolithic core views.
- Decomposed `K9k/Services/ClusterStore.swift` into `ClusterStore.swift`, `TerminationObserver.swift`, and 10 cohesive extension files (`+Connection`, `+ResourceBrowser`, `+NavigationHistory`, `+RBAC`, `+WorkloadActions`, `+TerminalAndLogs`, `+PortForward`, `+Manifests`, `+Observability`, `+K9sConfig`); split `RecoveryModels.swift` into `KubeconfigStatusModels.swift`, `SensitiveMetadataRedactor.swift`, `OperationalDiagnostic.swift`, and `OnboardingRecoveryPresentation.swift`; extracted `InspectorSection.swift` into `K9k/Models/`.
- Bumped `go` directive in `Backend/go.mod` to `1.27.1`, aligned indirect `k8s.io/*` modules to `v0.37.4` (staying compatible with `helm.sh/helm/v3 v3.22.2`), and replaced direct `gopkg.in/yaml.v3` imports with `go.yaml.in/yaml/v3`.
- Decomposed monolithic `Backend/internal/api/server.go` and `Backend/internal/kube/cluster.go` into cohesive domain files (`summary.go`, `exec.go`, `streams.go`, `manifest.go`, `handlers_context.go`, `handlers_resource.go`, `handlers_workload.go`, `contexts.go`, `resources.go`, `workloads.go`, `observability.go`).

## [0.2.2] - 2026-12-18

### Fixed
- Apply a context chosen during a slow context switch instead of dropping it (#57).
- Fix flaky exec redaction test (#56).
- Build and verify the release archive atomically before replacing it (#54).
- Redact error text carried inside successful results (#53).
- Do not pass `--target` in release workflow when the tag already exists (#52).

### Changed
- Share a single constant for the All Namespaces selection (#59).
- Skip macOS runner and Go steps on docs-only pull requests (#60).
- Remove legacy ApprovaBot workflow (#51).

## [0.2.1] - 2026-12-17

### Security
- Redact credentials and home paths from helper error output (#50).

## [0.2.0] - 2026-12-17

### Added
- M2 milestone: onboarding, RBAC/context recovery, logs/rollout improvements, accessibility, and release hardening (#49).
- Community health files (`CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, `SECURITY.md`, issue/PR templates) and README badges (#48).
- First-run onboarding, permission recovery, disposable isolation, and local preview qualification (#22).

### Fixed
- Disable the Namespace menu when it has no actions (#40).
- Exclude the current rollout revision from rollback at zero replicas (#33).
- Serialize port-forward retries and close by stable forward identity (#37, #38).

### Changed
- Update Go dependencies (`k8s.io/*` minor/patch group) (#21, #47).
- Test proposed review adapter changes and identify failed advisory stages (#46).

## [0.1.1] - 2026-10-24

### Fixed
- Homebrew cask style, node drain safety checks, rollback verb handling, and image reference guard (#17).

### Changed
- Update Go dependencies (`helm.sh/helm/v3`, `k8s.io/*` minor/patch groups) (#18, #19).

## [0.1.0] - 2026-10-18

### Added
- Initial release workflow (macOS app zip, `k9k-core` binaries, checksums, Homebrew cask) (#16).
- Zola documentation site and GitHub Pages workflow (#11, #12).
- MIT license, `NOTICE.md`, and `THIRD_PARTY_NOTICES.md` for Apple sample-derived code (#5).
- Dependabot configuration for Go modules and GitHub Actions (#8).

### Security
- Fix plugin shell injection, unsandboxed entitlements, safe batch removal, and upload backpressure (#15).

### Changed
- Upgrade to Go 1.27, refresh dependencies, and add `k9k-core` tests (#13, #14).
