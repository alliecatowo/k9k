# K9k Accessibility & Diagnostics Surface Contract

This document defines K9k's source-grounded accessibility landmarks, keyboard shortcut parity, system accessibility environment handling (`K9K-A11Y-019`), redacted diagnostic boundaries, and the split between offline automated checks and manual verification in a visible macOS native session.

## 1. Accessibility Landmarks & Stable Identifiers

K9k uses native macOS SwiftUI controls (`NavigationSplitView`, `Table`, `Form`, `Picker`, `Menu`, `DisclosureGroup`, and native sheets) and assigns stable `accessibilityIdentifier`s alongside explicit VoiceOver labels, values, hints, and `.isHeader` traits.

### VoiceOver Semantics Rules

- **Section headings**: `NavigationHelpView`, `ResourceSelectorsView`, and `SettingsView` mark every section header with `.accessibilityAddTraits(.isHeader)` so VoiceOver Rotor heading navigation jumps deterministically across sections.
- **Leaf summaries vs. interactive banners**: Read-only summary rows (`helpRow`, `settings.kubeconfigError`, `onboarding.disposableBanner`, `ResourceInspectorView.inspectorHeader`) combine children (`.accessibilityElement(children: .combine)` or `.ignore` with explicit spoken label/value/hint). Banners containing interactive buttons (`settings.contextSelectionError`) use `.accessibilityElement(children: .contain)` so VoiceOver reaches both the diagnostic text and its `Dismiss` control.
- **Decorative glyphs**: Redundant SF Symbols paired with text are marked `.accessibilityHidden(true)`. Toolbar favourite-namespace entries announce `"<namespace>, favourite namespace"` rather than reading a raw star character.
- **Disambiguated action buttons**: Repeating row buttons include target identity in their VoiceOver labels (for example `"Use context <name>"`, `"Remove favourite namespace <namespace>"`, `"Edit K9s <file> file"`, `"Apply saved query <name>"`, `"Delete saved query <name>"`).

### Stable `accessibilityIdentifier` Inventory

| Surface | Primary file | Stable identifiers |
| --- | --- | --- |
| Workspace toolbar & mode selectors | `K9k/Features/K9kRootView.swift` | `toolbar.contextPicker`, `toolbar.namespacePicker`, `toolbar.backButton`, `toolbar.forwardButton`, `toolbar.refreshButton`, `toolbar.namespaceMenu` (`.enterCustom`, `.reload`, `.toggleFavorite`), `toolbar.selectorsButton`, `toolbar.importManifestButton`, `toolbar.commandPaletteButton`, `toolbar.navigationHelpButton`, `toolbar.toggleInspectorButton`, `toolbar.resourceActionsMenu`, `toolbar.actions.checkAccess`, `toolbar.actions.effectiveRBAC`, `toolbar.actions.pulse`, `toolbar.actions.readOnlyToggle`, `inspector.compactDoneButton` |
| Menu commands | `K9k/App/K9kApp.swift`, `K9k/App/WorkspaceCommandRouter.swift` | `command.filterResources`, `command.filterLogLines` |
| Settings (`⌘,`) | `K9k/Features/SettingsView.swift` | `settings.readOnlyToggle`, `settings.section.kubeconfig`, `settings.kubeconfigSource`, `settings.kubeconfigPath`, `settings.kubeconfigStatus`, `settings.kubeconfigError`, `settings.chooseKubeconfigButton`, `settings.reloadKubeconfigButton`, `settings.useDefaultKubeconfigButton`, `settings.disposableNotice`, `settings.section.activeContext`, `settings.activeContextName`, `settings.activeContextCluster`, `settings.defaultNamespacePicker`, `settings.saveDefaultNamespaceButton`, `settings.section.contexts`, `settings.contextSelectionError`, `settings.dismissContextSelectionErrorButton`, `settings.manageContextsButton`, `settings.section.favoriteNamespaces`, `settings.section.k9sCompatibility`, `settings.k9sConfigDirectory`, `settings.reloadK9sConfigButton` |
| Keyboard & Navigation Help (`⌘?`) | `K9k/Features/NavigationHelpView.swift` & `K9k/App/WorkspaceCommandRouter.swift` | `navigationHelp.title`, `navigationHelp.doneButton`, `navigationHelp.searchField`, `navigationHelp.section.navigation`, `navigationHelp.section.inspectorAndLogs`, `navigationHelp.section.clusterAndPermissions`, `navigationHelp.section.settingsAndHelp`, `navigationHelp.section.recentNavigation`, `navigationHelp.shortcut.*` (19 individual shortcut rows including `navigationHelp.shortcut.logMatchNavigation`), `navigationHelp.recentEmpty`, `navigationHelp.recent.<index>`, `navigationHelp.historyPrivacyNotice` |
| Kubernetes Selectors (`⇧⌘F`) | `K9k/Features/ResourceSelectorsView.swift` | `selectors.title`, `selectors.section.currentResource`, `selectors.currentContext`, `selectors.currentType`, `selectors.currentNamespace`, `selectors.section.selectors`, `selectors.labelField`, `selectors.fieldField`, `selectors.section.savedQueries`, `selectors.savedQueriesEmpty`, `selectors.savedQuery.<uuid>`, `selectors.deleteSavedQuery.<uuid>`, `selectors.savedQueryNameField`, `selectors.saveQueryButton`, `selectors.clearButton`, `selectors.cancelButton`, `selectors.applyButton` |
| Sidebar | `K9k/Features/SidebarView.swift` | `sidebar.clusterHeadline`, `sidebar.connectionStatus`, `sidebar.disposableBadge`, `sidebar.namespaceDiagnosticBadge`, `sidebar.reloadKubeconfig` |
| Browser, Inspector & Command Palette | `K9k/Features/ResourceBrowserView.swift`, `K9k/Features/ResourceInspectorView.swift`, `K9k/Features/CommandPaletteView.swift` | `browser.filterField`, `inspector.secretRevealToggle`, `commandPalette.searchField` |
| Pod Logs (`⌘L`) | `K9k/Features/LogStreamView.swift` | `logs.inlineError`, `logs.retryButton`, `logs.reattachButton`, `logs.pauseButton`, `logs.followButton`, `logs.lifecycleStatus`, `logs.filterField`, `logs.previousMatchButton`, `logs.nextMatchButton`, `logs.clearFilterButton`, `logs.lineCount`, `logs.matchCount`, `logs.streamEndedStrip`, `logs.pausedStrip` |
| Pulse metrics | `K9k/Features/PulseView.swift` | `pulse.inlineError`, `pulse.refreshButton`, `pulse.closeButton`, `pulse.cpuChart`, `pulse.memoryChart` |
| Access Check & Effective RBAC | `K9k/Features/AccessCheckView.swift`, `K9k/Features/EffectiveRBACView.swift` | `accessCheck.resultState`, `accessCheck.guidance`, `accessCheck.scopeSuggestedNamespaceButton`, `accessCheck.retryButton`, `effectiveRBAC.coverageState` |
| Onboarding, Context Manager & Recovery | `K9k/Features/OnboardingRecoveryView.swift`, `K9k/Models/OnboardingRecoveryPresentation.swift`, `K9k/Features/CustomNamespaceSheet.swift`, `K9k/Features/KubeconfigContextManagerView.swift`, `K9k/Features/RolloutHistorySection.swift` | `onboarding.disposableBanner`, `onboarding.contextSelectionError`, `onboarding.setupSteps`, `onboarding.sourceSummary`, `onboarding.reloadButton` (defined in `OnboardingRecoveryPresentation.swift`), `onboarding.chooseKubeconfigButton` (defined in `OnboardingRecoveryPresentation.swift`), `onboarding.useDefaultButton` (defined in `OnboardingRecoveryPresentation.swift`), `onboarding.manageContextsButton` (defined in `OnboardingRecoveryPresentation.swift`), `onboarding.diagnosticsTechnicalDetails`, `diagnostic.technicalDetails`, `customNamespace.textField`, `contextManager.reloadButton`, `contextManager.inlineError`, `contextManager.selectionError`, `contextManager.connectionDiagnostic`, `contextManager.searchField`, `contextManager.filterScope`, `contextManager.readinessCallout`, `rolloutHistory.loadButton`, `rolloutHistory.refreshButton`, `rolloutHistory.summary`, `rolloutRevision.readOnlyNotice`, `rolloutRevision.readOnlyGuidance`, `rolloutRevision.rollbackButton` |

## 2. Authoritative Keyboard Shortcut Table

`WorkspaceCommandRouter.shortcutSections` (`K9k/App/WorkspaceCommandRouter.swift`) is the single source of truth rendered by `NavigationHelpView` (`K9k/Features/NavigationHelpView.swift`) and kept in parity with `K9kApp` (`K9k/App/K9kApp.swift`). Each row exposes a spoken VoiceOver value (e.g. `"Option Command L"`) rather than relying on raw symbol pronunciation.

| Section | Command | Menu path | Shortcut | Spoken VoiceOver value | Routing / behavior |
| --- | --- | --- | --- | --- | --- |
| Quick navigation | Open Command Palette | Navigate → Open Command Palette… | `⌘K` | Command K | `WorkspaceCommandRouter.Command.openCommandPalette` |
| Quick navigation | Filter Resources / Log Lines | Navigate → Filter Resources / Filter Log Lines | `⌘F` | Command F | Context-aware `[U2]`: `WorkspaceCommandRouter.requestFilterFocus()` targets `browser.filterField` normally or `LogStreamView` while any log filter scope is registered |
| Quick navigation | Kubernetes Selectors | Navigate → Kubernetes Selectors… | `⇧⌘F` | Shift Command F | `WorkspaceCommandRouter.Command.openSelectors` -> `ResourceSelectorsView` |
| Quick navigation | Refresh / Reload Logs | Navigate → Refresh | `⌘R` | Command R | `WorkspaceCommandRouter.requestRefresh()` routes to `LogStreamView` reload while Pod Logs is open, otherwise dispatches `Command.refresh` |
| Quick navigation | Go Back / Forward | Navigate → Go Back / Go Forward | `⌘[ / ⌘]` | Command Left Bracket or Command Right Bracket | Per-context history `[U1]` (`ClusterStore.navigateBack()` / `navigateForward()`) |
| Quick navigation | New Cluster Window | File → New Cluster Window | `⇧⌘N` | Shift Command N | `openWindow(id: "workspace")` in `K9kApp` (per-window store isolation tracked under `K9K-APP-025`) |
| Inspector & logs | Toggle Inspector | Navigate → Toggle Inspector | `⌥⌘I` | Option Command I | `WorkspaceCommandRouter.Command.toggleInspector` (wide in-flow split panel or compact sheet) |
| Inspector & logs | Inspector Tabs | Navigate → Inspector: Overview / Events / Raw JSON / Metadata | `⌘1 – ⌘4` | Command 1 through Command 4 | `WorkspaceCommandRouter.Command.selectInspectorSection(_:)` (reveals inspector if hidden) |
| Inspector & logs | View Pod Logs | Navigate → View Pod Logs | `⌘L` | Command L | `WorkspaceCommandRouter.Command.openLogs` (enabled when selected resource is a Pod) |
| Inspector & logs | Next / Previous Log Match | Pod Logs → Filter | `⌘G / ⇧⌘G` | Command G or Shift Command G | Jumps to the next or previous matching line while filtering Pod logs |
| Cluster, contexts & permissions | Manage Contexts | Cluster → Manage Contexts… | `⇧⌘C` | Shift Command C | `WorkspaceCommandRouter.Command.openContextManager` -> `KubeconfigContextManagerView` |
| Cluster, contexts & permissions | Choose Kubeconfig | Cluster → Choose Kubeconfig… | `⇧⌘O` | Shift Command O | `WorkspaceCommandRouter.Command.chooseKubeconfig` -> `KubeconfigFilePicker` |
| Cluster, contexts & permissions | Reload Kubeconfig | Cluster → Reload Kubeconfig | `⇧⌘R` | Shift Command R | `ClusterStore.reloadKubeconfig()` |
| Cluster, contexts & permissions | Enter Namespace | Cluster → Enter Namespace… | `⌥⌘N` | Option Command N | `WorkspaceCommandRouter.Command.openCustomNamespace` -> `CustomNamespaceSheet` |
| Cluster, contexts & permissions | Toggle Read-only Mode | Cluster → Read-only Mode | `⌥⌘L` | Option Command L | Toggles `ClusterStore.isReadOnly` (enforced locally and replayed to every `k9k-core` helper) |
| Cluster, contexts & permissions | Check Access | Cluster → Check Access… | `⇧⌘A` | Shift Command A | `WorkspaceCommandRouter.Command.openAccessCheck` -> `AccessCheckView` |
| Settings, help & dialogs | Settings | K9k → Settings… | `⌘,` | Command Comma | Native macOS `Settings` scene (`SettingsView`) |
| Settings, help & dialogs | Keyboard & Navigation Help | Help → K9k Keyboard & Navigation Help | `⌘?` | Command Question Mark | `WorkspaceCommandRouter.Command.openNavigationHelp` -> `NavigationHelpView` |
| Settings, help & dialogs | Clear Filter / Dismiss Sheet | Active Filter or Modal Sheet | `Esc` | Escape | Clears/exits focused filter (`ResourceBrowserView`, `LogStreamView`) or dismisses active sheet (`.keyboardShortcut(.cancelAction)` / `.onExitCommand`) |

### Deterministic Command Dispatch

`WorkspaceCommandRouter` queues dispatched commands in a bounded FIFO queue (capped at 32 pending commands) and `K9kRootView` drains all queued commands on `dispatchCount` changes. Back-to-back menu or palette dispatches in the same RunLoop turn are never overwritten, while overlapping `LogStreamView` filter scopes keep `⌘F` and `⌘R` routed to Pod Logs until the final scope unregisters (`[U2]`).

## 3. System Accessibility Environments

- **Reduce Motion (`@Environment(\.accessibilityReduceMotion)`)**:
  - `K9kRootView` wraps inspector visibility transitions, workspace command sheet triggers, and context-switch dismissals in `Transaction(disablesAnimations: true)` when Reduce Motion is enabled.
  - `NavigationHelpView`, `ResourceSelectorsView`, and `SettingsView` disable dismissal/sheet transition animations under Reduce Motion.
  - `ResourceInspectorView` skips its 260 ms reveal-handoff delay immediately when Reduce Motion is active (`handleInspectorReveal` and `onChange(of: accessibilityReduceMotion)`).
  - `LogStreamView` guards both `scrollToLatest` and `scrollToActiveMatch` on `accessibilityReduceMotion`.
- **Reduce Transparency (`@Environment(\.accessibilityReduceTransparency)`)**:
  - `K9kRootView` replaces `.regularMaterial` on the wide in-flow trailing inspector panel with opaque `WindowBackgroundShapeStyle.windowBackground` whenever Reduce Transparency or Increase Contrast is enabled.
  - Dense content surfaces (resource tables, onboarding/recovery, logs, inspector forms) already use flat `WindowBackgroundShapeStyle.windowBackground` or native grouped `Form` surfaces.
- **Increase Contrast (`@Environment(\.colorSchemeContrast)` & `@Environment(\.backgroundProminence)`)**:
  - `ResourceStatusStyle` (`K9k/Features/ResourceStatusStyle.swift`) renders concrete non-type-erased `ResourceBrowserView` table cells observing `backgroundProminence`, `colorSchemeContrast`, and `colorScheme` so Pink, Blue, and Graphite focused and inactive selections remain legible (Issue #35).
  - `K9kRootView` switches the wide inspector panel to an opaque window background and renders a 1 pt high-contrast leading separator boundary.
  - `NavigationHelpView`, `ResourceSelectorsView`, and `SettingsView` upgrade secondary captions, shortcut keycaps, status labels, and warning/error banners to `.primary` text with higher-contrast borders/fills when `colorSchemeContrast == .increased`.
- **Differentiate Without Color**:
  - Connection status in `SidebarView` and `SettingsView`, Active/Invalid context status in `SettingsView`, Read-only Mode lock states, HTTP benchmark chart series, and kubeconfig/context error banners always pair an SF Symbol or shape with explicit text rather than relying on color alone.
- **Full Keyboard Access & Resizable Sheets**:
  - `NavigationHelpView` (`minWidth: 580, idealWidth: 660, minHeight: 520, idealHeight: 680`) and `ResourceSelectorsView` (`minWidth: 480, idealWidth: 560, minHeight: 420, idealHeight: 480`) use resizable frames rather than brittle fixed heights, focus primary inputs on appear (`ResourceSelectorsView`), and support `Esc` dismissal.

## 4. Redacted Diagnostics Boundary Policy

K9k enforces a two-layer redaction boundary so raw credentials, tokens, certificates, and host-identifying filesystem paths are never exposed in UI diagnostics:

1. **Backend (`k9k-core`) Structural Boundary**:
   - Swift never opens or parses kubeconfig files directly.
   - `kubeconfig.status` and `context.inspect` serialize only file paths/readability, context/cluster/user reference names, and structural diagnostics — never server URLs, bearer tokens, passwords, client keys, certificate data, or exec auth arguments.
   - `sanitizeParseError` (`Backend/internal/kube/kubeconfig_status.go`) bounds parse errors to one line (`<= 240` UTF-8 **runes** plus `"…"` truncation) to prevent leaking multi-line YAML bodies.
   - Disposable-only mode (`--disposable-only` / `K9K_DISPOSABLE_ONLY=1`) refuses `~/.kube` (including APFS firmlinks and case variants), non-loopback endpoints, proxies, exec/auth plugins, and external credential/CA file paths.
2. **Unified UI Redaction (`SensitiveMetadataRedactor` in `K9k/Models/SensitiveMetadataRedactor.swift`)**:
   - All diagnostic strings rendered in root alerts, Settings, Context Manager, Pulse (UI and JSON export), Inspector (`deleteAccess.reason`), and local scanner output pass through the unified precompiled `SensitiveMetadataRedactor` (with `RootDiagnosticsRedactor` and `ImageScanOutputRedactor` compatibility aliases).
   - Displayed kubeconfig and K9s configuration paths pass through `SensitiveMetadataRedactor.redactPath(_:)`.
   - `Secret` payloads and sensitive annotations (`last-applied-configuration`) are redacted behind an explicit reveal gate in `ResourceInspectorView`, excluded from table JSON export, and copied with concealed/transient pasteboard flags via `SensitivePasteboard` (`K9k/Features/SensitivePasteboard.swift`).
   - Redaction guarantees:
     - Multi-line, encrypted (`Proc-Type:`/`DEK-Info:`), or truncated PEM private key blocks -> `<redacted-private-key>`
     - JWT/JWE-shaped bearer tokens -> `<redacted-token>`
     - `Authorization` / `Bearer` / `Basic` / `Digest` / `Cookie` / `Set-Cookie` headers and inline key-value/JSON credential assignments -> `<redacted>`
     - URL userinfo (`scheme://user:pass@host`) and sensitive query parameters -> `<redacted>`
     - Host home directory prefixes (`/Users/<username>/`, `/private/Users/<username>/`, `/System/Volumes/Data/Users/<username>/`, `NSHomeDirectory()`) -> `~/`
     - macOS per-user temporary directory prefixes -> `<temp>/`
     - Alert diagnostic length bounded to 600 characters with `"…"` truncation.
3. **Adjacent Redacted Surfaces**:
   - `ResourceNavigationEntry` and `SavedResourceQuery` store only resource identity and selector scope (never object contents, credentials, or endpoints).
   - `DiagnosticTechnicalDetailsDisclosure` (`OnboardingRecoveryView.swift`) keeps verbose backend/Kubernetes technical detail collapsed by default.

## 5. Verification Split: Automated vs. Visible Native Slot

### Automated Offline Verification (Headless CI / Serialized Build Slot)

- `Scripts/test-macos-ui-harness.sh`: compiles `WorkspaceCommandRouter.swift`, `NavigationHelpView.swift`, `ResourceSelectorsView.swift`, and peer views with `-swift-version 6`, asserts `[U1]`/`[U2]` routing and offscreen SwiftUI layout finiteness across zero-window runs.
- `Scripts/test-wave4-views.sh`, `Scripts/test-wave5-part1.sh`, `Scripts/test-wave5-part2.sh`: verify `ResourceStatusStyle` contrast/selection styling, `LogStreamReloadScheduler`, `LogLineBuffer`, `CommandPaletteMatcher`, `SensitivePasteboard`, `SyntaxHighlighter`, and operational view contracts.
- `Scripts/check-workspace-geometry.sh`: verifies three-column geometry invariants and confirms `K9kRootView.swift` keeps the trailing inspector in-flow.
- `Scripts/test-onboarding-recovery.sh` & Go backend tests (`go test -race ./...`): verify credential-free `kubeconfig.status`, `context.inspect`, and disposable-only isolation.
- Full Xcode app build (`xcodebuild`): compiles the complete macOS target.

### Manual Verification Required in Visible Native Slot (`K9K-A11Y-019`)

Headless harnesses cannot evaluate live macOS Accessibility Inspector / VoiceOver speech, AppKit focus rings, or compositor contrast ratios. Before closing `K9K-A11Y-019` for release, run a visible native macOS pass (using a disposable Kind kubeconfig) covering:

1. **VoiceOver speech & Rotor navigation**:
   - Open Navigation Help (`⌘?`), navigate headings via Rotor, confirm each shortcut row announces `<Title>, <Spoken Shortcut>, <Menu Path + Detail>`, and dismiss with `Esc`.
   - Open Kubernetes Selectors (`⇧⌘F`), confirm initial keyboard focus lands in `Kubernetes label selector`, verify Label/Field/Saved Query VoiceOver announcements, and dismiss with `Esc`.
   - Walk main toolbar and Settings (`⌘,`), confirming every control announces its role, current value, and context-specific label.
   - Verify dynamic `Table` rows in `ResourceBrowserView` across Pink/Blue/Graphite Accent Colors (Light/Dark) and live arrow-key navigation in `CommandPaletteView` (`K9K-UI-011`).
2. **Display accessibility toggles** (System Settings → Accessibility → Display, in both Light and Dark appearance):
   - **Reduce Motion**: toggle inspector (`⌥⌘I`), switch contexts, and open/dismiss Help/Selectors/Settings sheets with zero slide/fade motion and immediate inspector overview population.
   - **Reduce Transparency**: confirm the trailing inspector renders with an opaque system window background instead of translucent material.
   - **Increase Contrast**: confirm crisp trailing-inspector divider, bordered shortcut keycaps in Help, readable secondary text, and bordered error banners in Settings.
   - **Differentiate Without Color**: confirm connection status, Active/Invalid contexts, Read-only Mode, and diagnostic banners remain unambiguous via icons and text.
3. **Full Keyboard Access**:
   - Complete an end-to-end keyboard-only workflow (`⇧⌘O` -> `⇧⌘C` -> `⌘K` -> `⌘F` -> `⇧⌘F` -> `⌘1`–`⌘4` -> `⌘L` -> `⌘F` -> `⌘G` -> `Esc` -> `⌥⌘L` -> `⌘,` -> `⌘?` -> `Esc`) without touching the pointer.
