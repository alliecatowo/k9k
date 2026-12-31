# K9k Roadmap

This roadmap tracks K9k's path from the synced `v0.2.2` baseline (`3c9d8f1`) to full K9s parity and notarized macOS production readiness. For the itemized defect ledger, see [Docs/MASTER_AUDIT_INVENTORY.md](Docs/MASTER_AUDIT_INVENTORY.md).

## Acceptance Rule for K9s Parity

Every parity row moves from `Partial` to `Complete` only when it satisfies all five criteria in [Docs/K9S_PARITY.md](Docs/K9S_PARITY.md):
1. Native macOS UI (SwiftUI/AppKit HIG-aligned, accessible, keyboard-driven).
2. Safe error handling, redaction, and read-only/disposable isolation enforcement.
3. Exact IPC contract documented in [Docs/IPC_PROTOCOL.md](Docs/IPC_PROTOCOL.md).
4. Automated tests covering happy, error, permission-denied, and concurrency paths.
5. Truthful status reflected in `README.md`, `Docs/K9S_PARITY.md`, and `Docs/site/`.

## Remediation & Development Waves

### Wave 1 — Foundation, Tracking & Go Core Hardening
- Master audit inventory, `CHANGELOG.md`, `ROADMAP.md`.
- Complete `internal/protocol` redaction hardening, recursive `Error.Details` sanitization, typed IPC constants (`operations.go`), and `FailureWithDetails`.
- `internal/config` APFS firmlink / NFC-NFD / fail-closed symlink / `os.OpenRoot` hardening, bounded regular-file reads, concurrent `SaveDocument` safety, strict parser validation, `<dir>/plugins/*.yaml`, and `inputs` confirmation defaults.
- `cmd/k9k-core` stderr sanitization, CLI edge cases, and `Backend/go.mod` alignment (`go 1.27.1`, `k8s.io/* v0.37.4`, `go.yaml.in/yaml/v3`).

### Wave 2 — Go Backend API & Kubernetes Hardening + Parity Streams
- Close disposable-only proxy/case/symlink/AuthInfo bypasses (`kubeconfig_status.go`).
- Fix synchronous `policy.readOnly` ordering, `helm.upgrade.plan` gating, active session shutdown, `execInput` EOF drain, `Server.Run` `WaitGroup` race, and token-guarded `exec` cleanup.
- Harden Helm tar decompression bounds, upgrade digest context binding, and paginated `helmHistory`.
- Fix `EffectiveRBAC`, `RollbackDeployment`, `relationships.go`, `startWatch`, `startPortForward`, `DrainNode`, `RolloutHistory`, `TriggerCronJob`, and unified summarization.
- **Parity features:** `events.watch` (`events.k8s.io/v1` with `core/v1` fallback — `K9K-OPS-005`), `portforward.resolveService` (`K9K-PERF-009`), optional UID/resourceVersion mutation preconditions (`K9K-MUT-007`), partial discovery warnings.
- Unit & race tests (`helm_test.go`, security/concurrency regressions) and modular decomposition of `server.go` / `cluster.go`.

### Wave 3 — Swift Core, Store, IPC & App Shell
- Gate `K9K_CORE_PATH` in Release, restrict OSC 8 terminal links, close APFS case/firmlink disposable gaps, fix `JSONValue.intValue` & `Dictionary(uniqueKeysWithValues:)` traps, disable `SIGPIPE`.
- Harden `CoreClient` (EOF spin, FIFO delivery, malformed envelopes, policy/session sync loop, `cancel` dead-helper guard, `deinit`, allowlist disposable env).
- Fix `ClusterStore` watch event name (`resource.watch.event`), `updateNodeDrainAccess` API group, `renameKubeContext`, `connect`/`selectContext` races, `contextGeneration` guards, progressive pagination (`K9K-PERF-006`), `ImageScanPreferences` secret persistence, `PulseHistoryExporter` CSV locale, `WindowSizeConfigurator`, and `WorkspaceCommandRouter` multi-window routing.
- Unify `SensitiveMetadataRedactor` across the Swift app and decompose `ClusterStore.swift` / `RecoveryModels.swift`.

### Wave 4 — SwiftUI Core Views & Accessibility
- Fix **Issue #35** accent/contrast selection legibility in `ResourceBrowserView`.
- Redact Secrets in Inspector Raw JSON/Metadata and row JSON export; fix right-click Delete target bug; disable `K9s Plugins` in Read-only/Disposable modes.
- Implement interactive `TableColumn` sorting.
- Fix `LogStreamView` lifecycle, debounce (`audit/dec17-wave2-c`), wrapping, Jump-to-Latest, `⌘R`/`⌘J`, and incremental buffering.
- Fix `PulseView` unit parser/refresh/context reset, `CommandPaletteView` gating/ranking/double-submit, `KubeconfigContextManagerView` validation/cache, `ResourceInspectorView` rollout details, `SidebarView` preferred groups, and cross-view accessibility.

### Wave 5 — SwiftUI Operational Views
- Fix `ManifestWorkspaceView` `created == true` removal filter, symlink safety, and delete dead `ManifestImportView.swift`.
- Fix `ManifestEditorView` **Apply…** access check and Secret reveal gating.
- Harden `K9sPluginRunnerView` (no shell injection, context/kubeconfig injection, read-only/disposable guard, bounded output).
- Fix `HTTPBenchmarkView` redirect SSRF, response body streaming, concurrency, and IPv6/query URLs.
- Fix `PodFileTransferView` tar option injection, `k9k-core` leak, `0o755` dir mode, pre-1970 mtime, symlink extraction safety, and background I/O.
- Harden `ScaleWorkloadView`, `NodeDrainView`, `NodeShellView`, `DebugContainerView`, `TerminalSessionView`, `HostSSHTerminalView`, `ImageScanView`, `K9sConfigEditorView`, `Helm*View`, `RelationshipGraphView`, `EffectiveRBACView`, `AccessCheckView`, `ResourceSelectorsView`, `SyntaxHighlightedTextView`.

### Wave 6 — CI/CD, Scripts, Packaging, Tooling & Tests
- Trusted default-branch `workflow_run` Dependabot workflow (resolving **Issue #39**).
- Dependabot `ignore` rule holding `k8s.io/* < 0.38.0` until Helm adds `DeleteWithResult`.
- Shared Ruby path guard fixing `Dir.home` -> `Etc.getpwuid` and parent-symlink checks across all 5 guards.
- Fix `golangci-lint` version, `notarize.sh` keychain credentials & `stapler validate`, `release.yml` SSH pinning/prerelease guards/SBOM/tests, `package-preview.sh` fail-closed checksum & atomic archive, `kind-seed.sh` token handling, `kind-smoke-driver.rb` RBAC warning assertions, `project.pbxproj` cleanup, `mise.toml`, ShellCheck, and Swift/Go test parity.

### Wave 7 — Documentation, Site Sync & Final Verification
- Sync `Docs/IPC_PROTOCOL.md`, `Docs/ARCHITECTURE.md`, `Docs/K9S_PARITY.md`, `Docs/SIGNING_AND_NOTARIZATION.md`, `Docs/ACCESSIBILITY_AND_DIAGNOSTICS.md`, `Docs/RELEASE_AUDIT.md`, `README.md`, `CONTRIBUTING.md`, `THIRD_PARTY_NOTICES.md`, `NOTICE.md`, and `Docs/site/`.
- Add Zola PR validation in CI, clean orphaned media, and run full end-to-end verification.

## Owner-Gated / Longer-Horizon Milestones
- Developer ID signing, notarization, and Gatekeeper-verified distribution (`K9K-REL-016`).
- GitHub Ruleset `29962710` `github-actions[bot]` bypass removal.
- Multi-window independent `ClusterStore` (`K9K-APP-025`).
- Bounded local Kustomize rendering (`K9K-MAN-013`).
- Aggregate Workloads route + direct "Show Pods" jump (`K9K-NAV-014`).
- Multi-container merged Pod log streaming (`K9K-LOG-015`).
- Native XCTest / Swift Testing target (`K9K-QA-017`).
- Live macOS VoiceOver / AX / Accent Color verification pass (`K9K-A11Y-019`, `K9K-UI-011`).
- Remote Helm/OCI repository design (`K9K-HELM-023`) and Secret reveal audit policy (`K9K-SEC-021`).
