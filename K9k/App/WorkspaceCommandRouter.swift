import Foundation
import Observation

/// Lightweight command bus bridging native macOS Menu Bar `.commands`, the
/// Command Palette, and the active `K9kRootView` workspace without coupling
/// menu definitions to view-local `@State` bindings.
///
/// Commands are queued in deterministic FIFO order so back-to-back menu or
/// palette triggers within one RunLoop turn are never silently dropped, while
/// `⌘F` filter focus tracks overlapping Pod Logs scopes (`[U2]`) cleanly.
@MainActor
@Observable
final class WorkspaceCommandRouter {
    enum Command: Equatable {
        case openCommandPalette
        case openSelectors
        case toggleInspector
        case selectInspectorSection(ResourceInspectorView.InspectorSection)
        case openLogs
        case openCustomNamespace
        case openContextManager
        case openAccessCheck
        case openNavigationHelp
        case chooseKubeconfig
        case refresh

        var metadata: CommandMetadata {
            switch self {
            case .openCommandPalette:
                CommandMetadata(
                    title: "Open Command Palette",
                    menuPath: "Navigate → Open Command Palette…",
                    shortcut: "⌘K",
                    spokenShortcut: "Command K",
                    accessibilityIdentifier: "command.openCommandPalette"
                )
            case .openSelectors:
                CommandMetadata(
                    title: "Kubernetes Selectors",
                    menuPath: "Navigate → Kubernetes Selectors…",
                    shortcut: "⇧⌘F",
                    spokenShortcut: "Shift Command F",
                    accessibilityIdentifier: "command.openSelectors"
                )
            case .toggleInspector:
                CommandMetadata(
                    title: "Toggle Inspector",
                    menuPath: "Navigate → Toggle Inspector",
                    shortcut: "⌥⌘I",
                    spokenShortcut: "Option Command I",
                    accessibilityIdentifier: "command.toggleInspector"
                )
            case .selectInspectorSection(.overview):
                CommandMetadata(
                    title: "Inspector: Overview",
                    menuPath: "Navigate → Inspector: Overview",
                    shortcut: "⌘1",
                    spokenShortcut: "Command 1",
                    accessibilityIdentifier: "command.inspectorOverview"
                )
            case .selectInspectorSection(.events):
                CommandMetadata(
                    title: "Inspector: Events",
                    menuPath: "Navigate → Inspector: Events",
                    shortcut: "⌘2",
                    spokenShortcut: "Command 2",
                    accessibilityIdentifier: "command.inspectorEvents"
                )
            case .selectInspectorSection(.raw):
                CommandMetadata(
                    title: "Inspector: Raw JSON",
                    menuPath: "Navigate → Inspector: Raw JSON",
                    shortcut: "⌘3",
                    spokenShortcut: "Command 3",
                    accessibilityIdentifier: "command.inspectorRawJSON"
                )
            case .selectInspectorSection(.metadata):
                CommandMetadata(
                    title: "Inspector: Metadata",
                    menuPath: "Navigate → Inspector: Metadata",
                    shortcut: "⌘4",
                    spokenShortcut: "Command 4",
                    accessibilityIdentifier: "command.inspectorMetadata"
                )
            case .openLogs:
                CommandMetadata(
                    title: "View Pod Logs",
                    menuPath: "Navigate → View Pod Logs",
                    shortcut: "⌘L",
                    spokenShortcut: "Command L",
                    accessibilityIdentifier: "command.openLogs"
                )
            case .openCustomNamespace:
                CommandMetadata(
                    title: "Enter Namespace",
                    menuPath: "Cluster → Enter Namespace…",
                    shortcut: "⌥⌘N",
                    spokenShortcut: "Option Command N",
                    accessibilityIdentifier: "command.openCustomNamespace"
                )
            case .openContextManager:
                CommandMetadata(
                    title: "Manage Contexts",
                    menuPath: "Cluster → Manage Contexts…",
                    shortcut: "⇧⌘C",
                    spokenShortcut: "Shift Command C",
                    accessibilityIdentifier: "command.openContextManager"
                )
            case .openAccessCheck:
                CommandMetadata(
                    title: "Check Access",
                    menuPath: "Cluster → Check Access…",
                    shortcut: "⇧⌘A",
                    spokenShortcut: "Shift Command A",
                    accessibilityIdentifier: "command.openAccessCheck"
                )
            case .openNavigationHelp:
                CommandMetadata(
                    title: "Keyboard & Navigation Help",
                    menuPath: "Help → K9k Keyboard & Navigation Help",
                    shortcut: "⌘?",
                    spokenShortcut: "Command Question Mark",
                    accessibilityIdentifier: "command.openNavigationHelp"
                )
            case .chooseKubeconfig:
                CommandMetadata(
                    title: "Choose Kubeconfig",
                    menuPath: "Cluster → Choose Kubeconfig…",
                    shortcut: "⇧⌘O",
                    spokenShortcut: "Shift Command O",
                    accessibilityIdentifier: "command.chooseKubeconfig"
                )
            case .refresh:
                CommandMetadata(
                    title: "Refresh",
                    menuPath: "Navigate → Refresh",
                    shortcut: "⌘R",
                    spokenShortcut: "Command R",
                    accessibilityIdentifier: "command.refresh"
                )
            }
        }
    }

    struct CommandMetadata: Equatable, Hashable, Sendable {
        let title: String
        let menuPath: String
        let shortcut: String
        let spokenShortcut: String
        let accessibilityIdentifier: String
    }

    struct ShortcutReference: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let title: String
        let menuPath: String
        let shortcut: String
        let spokenShortcut: String
        let detail: String
        let accessibilityIdentifier: String
    }

    struct ShortcutSection: Identifiable, Equatable, Hashable, Sendable {
        let id: String
        let title: String
        let accessibilityIdentifier: String
        let shortcuts: [ShortcutReference]
    }

    enum FilterTarget: Equatable, Sendable {
        case resources
        case logs
    }

    /// Authoritative keyboard shortcut catalog mirrored by `NavigationHelpView`
    /// and aligned with `K9kApp` menu commands, `WorkspaceCommandRouter`
    /// routing (`[U1]`/`[U2]`), and macOS `Settings` (`⌘,`).
    static let shortcutSections: [ShortcutSection] = [
        ShortcutSection(
            id: "navigation",
            title: "Quick navigation",
            accessibilityIdentifier: "navigationHelp.section.navigation",
            shortcuts: [
                ShortcutReference(
                    id: "open-command-palette",
                    title: "Open Command Palette",
                    menuPath: "Navigate → Open Command Palette…",
                    shortcut: "⌘K",
                    spokenShortcut: "Command K",
                    detail: "Search Kubernetes resources, contexts, namespaces, K9s aliases, and operational actions.",
                    accessibilityIdentifier: "navigationHelp.shortcut.commandPalette"
                ),
                ShortcutReference(
                    id: "filter-context-aware",
                    title: "Filter Resources / Log Lines",
                    menuPath: "Navigate → Filter Resources / Filter Log Lines",
                    shortcut: "⌘F",
                    spokenShortcut: "Command F",
                    detail: "Context-aware filter: focuses the live resource table filter in the workspace, or the log-line filter when Pod Logs is open (press Esc to clear or exit).",
                    accessibilityIdentifier: "navigationHelp.shortcut.filter"
                ),
                ShortcutReference(
                    id: "kubernetes-selectors",
                    title: "Kubernetes Selectors",
                    menuPath: "Navigate → Kubernetes Selectors…",
                    shortcut: "⇧⌘F",
                    spokenShortcut: "Shift Command F",
                    detail: "Apply server-side label and field selectors to the list and live watch.",
                    accessibilityIdentifier: "navigationHelp.shortcut.selectors"
                ),
                ShortcutReference(
                    id: "refresh",
                    title: "Refresh / Reload Logs",
                    menuPath: "Navigate → Refresh",
                    shortcut: "⌘R",
                    spokenShortcut: "Command R",
                    detail: "Relist the current resource, retry connection on onboarding, or reload streamed logs while Pod Logs is open.",
                    accessibilityIdentifier: "navigationHelp.shortcut.refresh"
                ),
                ShortcutReference(
                    id: "history-back-forward",
                    title: "Go Back / Forward",
                    menuPath: "Navigate → Go Back / Go Forward",
                    shortcut: "⌘[ / ⌘]",
                    spokenShortcut: "Command Left Bracket or Command Right Bracket",
                    detail: "Move through recent resource lists within the active Kubernetes context (history stays isolated per context).",
                    accessibilityIdentifier: "navigationHelp.shortcut.history"
                ),
                ShortcutReference(
                    id: "new-cluster-window",
                    title: "New Cluster Window",
                    menuPath: "File → New Cluster Window",
                    shortcut: "⇧⌘N",
                    spokenShortcut: "Shift Command N",
                    detail: "Open another K9k workspace window.",
                    accessibilityIdentifier: "navigationHelp.shortcut.newWindow"
                ),
            ]
        ),
        ShortcutSection(
            id: "inspector-logs",
            title: "Inspector & logs",
            accessibilityIdentifier: "navigationHelp.section.inspectorAndLogs",
            shortcuts: [
                ShortcutReference(
                    id: "toggle-inspector",
                    title: "Toggle Inspector",
                    menuPath: "Navigate → Toggle Inspector",
                    shortcut: "⌥⌘I",
                    spokenShortcut: "Option Command I",
                    detail: "Show or hide the detail inspector panel.",
                    accessibilityIdentifier: "navigationHelp.shortcut.toggleInspector"
                ),
                ShortcutReference(
                    id: "inspector-tabs",
                    title: "Inspector Tabs",
                    menuPath: "Navigate → Inspector: Overview, Events, Raw JSON, Metadata",
                    shortcut: "⌘1 – ⌘4",
                    spokenShortcut: "Command 1 through Command 4",
                    detail: "Jump directly to Overview (⌘1), Events (⌘2), Raw JSON (⌘3), or Metadata (⌘4).",
                    accessibilityIdentifier: "navigationHelp.shortcut.inspectorTabs"
                ),
                ShortcutReference(
                    id: "view-pod-logs",
                    title: "View Pod Logs",
                    menuPath: "Navigate → View Pod Logs",
                    shortcut: "⌘L",
                    spokenShortcut: "Command L",
                    detail: "Open live container logs for the selected Pod (use ⌘F to filter, ⌘R to reload, Esc to close).",
                    accessibilityIdentifier: "navigationHelp.shortcut.podLogs"
                ),
            ]
        ),
        ShortcutSection(
            id: "cluster-permissions",
            title: "Cluster, contexts & permissions",
            accessibilityIdentifier: "navigationHelp.section.clusterAndPermissions",
            shortcuts: [
                ShortcutReference(
                    id: "manage-contexts",
                    title: "Manage Contexts",
                    menuPath: "Cluster → Manage Contexts…",
                    shortcut: "⇧⌘C",
                    spokenShortcut: "Shift Command C",
                    detail: "Inspect context references and switch contexts without exposing credentials.",
                    accessibilityIdentifier: "navigationHelp.shortcut.manageContexts"
                ),
                ShortcutReference(
                    id: "choose-kubeconfig",
                    title: "Choose Kubeconfig",
                    menuPath: "Cluster → Choose Kubeconfig…",
                    shortcut: "⇧⌘O",
                    spokenShortcut: "Shift Command O",
                    detail: "Bind K9k strictly to a chosen kubeconfig file without copying credentials.",
                    accessibilityIdentifier: "navigationHelp.shortcut.chooseKubeconfig"
                ),
                ShortcutReference(
                    id: "reload-kubeconfig",
                    title: "Reload Kubeconfig",
                    menuPath: "Cluster → Reload Kubeconfig",
                    shortcut: "⇧⌘R",
                    spokenShortcut: "Shift Command R",
                    detail: "Re-read kubeconfig from disk and re-evaluate onboarding diagnostics.",
                    accessibilityIdentifier: "navigationHelp.shortcut.reloadKubeconfig"
                ),
                ShortcutReference(
                    id: "enter-namespace",
                    title: "Enter Namespace",
                    menuPath: "Cluster → Enter Namespace…",
                    shortcut: "⌥⌘N",
                    spokenShortcut: "Option Command N",
                    detail: "Scope to a specific namespace by name when cluster namespace listing is denied.",
                    accessibilityIdentifier: "navigationHelp.shortcut.enterNamespace"
                ),
                ShortcutReference(
                    id: "toggle-read-only",
                    title: "Toggle Read-only Mode",
                    menuPath: "Cluster → Read-only Mode",
                    shortcut: "⌥⌘L",
                    spokenShortcut: "Option Command L",
                    detail: "Block mutating operations locally and in k9k-core while keeping inspection and context switching available.",
                    accessibilityIdentifier: "navigationHelp.shortcut.toggleReadOnly"
                ),
                ShortcutReference(
                    id: "check-access",
                    title: "Check Access",
                    menuPath: "Cluster → Check Access…",
                    shortcut: "⇧⌘A",
                    spokenShortcut: "Shift Command A",
                    detail: "Run a read-only Kubernetes SelfSubjectAccessReview for the active identity.",
                    accessibilityIdentifier: "navigationHelp.shortcut.checkAccess"
                ),
            ]
        ),
        ShortcutSection(
            id: "settings-help-dialogs",
            title: "Settings, help & dialogs",
            accessibilityIdentifier: "navigationHelp.section.settingsAndHelp",
            shortcuts: [
                ShortcutReference(
                    id: "settings",
                    title: "Settings",
                    menuPath: "K9k → Settings…",
                    shortcut: "⌘,",
                    spokenShortcut: "Command Comma",
                    detail: "Review Read-only Mode, kubeconfig status, active context default namespace, and K9s compatibility.",
                    accessibilityIdentifier: "navigationHelp.shortcut.settings"
                ),
                ShortcutReference(
                    id: "navigation-help",
                    title: "Keyboard & Navigation Help",
                    menuPath: "Help → K9k Keyboard & Navigation Help",
                    shortcut: "⌘?",
                    spokenShortcut: "Command Question Mark",
                    detail: "Open this native keyboard shortcut reference and recent resource navigation sheet.",
                    accessibilityIdentifier: "navigationHelp.shortcut.help"
                ),
                ShortcutReference(
                    id: "escape-dismiss",
                    title: "Clear Filter / Dismiss Sheet",
                    menuPath: "Active Filter or Modal Sheet",
                    shortcut: "Esc",
                    spokenShortcut: "Escape",
                    detail: "Clear or exit the focused filter field, or close the active sheet such as Command Palette, Logs, Selectors, or Help.",
                    accessibilityIdentifier: "navigationHelp.shortcut.escape"
                ),
            ]
        ),
    ]

    private static let maxQueuedCommands = 32

    private var activeLogFilterScopeIDs: Set<UUID> = []
    private var commandQueue: [Command] = []
    private(set) var dispatchCount = 0
    private(set) var resourceFilterFocusCount = 0
    private(set) var logFilterFocusCount = 0

    var pendingCommand: Command? {
        commandQueue.first
    }

    var pendingCommandCount: Int {
        commandQueue.count
    }

    var activeFilterTarget: FilterTarget {
        activeLogFilterScopeIDs.isEmpty ? .resources : .logs
    }

    var isLogFilterActive: Bool {
        activeFilterTarget == .logs
    }

    var activeLogFilterScopeCount: Int {
        activeLogFilterScopeIDs.count
    }

    var filterMenuTitle: String {
        isLogFilterActive ? "Filter Log Lines" : "Filter Resources"
    }

    var filterAccessibilityLabel: String {
        isLogFilterActive ? "Filter log lines" : "Filter resources"
    }

    var filterAccessibilityHint: String {
        isLogFilterActive
            ? "Focuses the active Pod Logs filter field"
            : "Focuses the resource table filter field"
    }

    var filterAccessibilityIdentifier: String {
        isLogFilterActive ? "command.filterLogLines" : "command.filterResources"
    }

    func registerLogFilterScope(_ id: UUID) {
        activeLogFilterScopeIDs.insert(id)
    }

    func unregisterLogFilterScope(_ id: UUID) {
        activeLogFilterScopeIDs.remove(id)
    }

    func requestFilterFocus() {
        switch activeFilterTarget {
        case .resources:
            resourceFilterFocusCount &+= 1
        case .logs:
            logFilterFocusCount &+= 1
        }
    }

    func send(_ command: Command) {
        if commandQueue.count >= Self.maxQueuedCommands {
            commandQueue.removeFirst()
        }
        commandQueue.append(command)
        dispatchCount &+= 1
    }

    func consume() -> Command? {
        guard !commandQueue.isEmpty else { return nil }
        return commandQueue.removeFirst()
    }
}
