import Foundation
import Observation

/// Lightweight command bus bridging native macOS Menu Bar `.commands`, the
/// Command Palette, and the active `K9kRootView` workspace without coupling
/// menu definitions to view-local `@State` bindings.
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
    }

    enum FilterTarget: Equatable {
        case resources
        case logs
    }

    private var activeLogFilterScopeIDs: Set<UUID> = []
    private(set) var pendingCommand: Command?
    private(set) var dispatchCount = 0
    private(set) var resourceFilterFocusCount = 0
    private(set) var logFilterFocusCount = 0

    var activeFilterTarget: FilterTarget {
        activeLogFilterScopeIDs.isEmpty ? .resources : .logs
    }

    var isLogFilterActive: Bool {
        activeFilterTarget == .logs
    }

    var filterMenuTitle: String {
        isLogFilterActive ? "Filter Log Lines" : "Filter Resources"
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
        pendingCommand = command
        dispatchCount &+= 1
    }

    func consume() -> Command? {
        defer { pendingCommand = nil }
        return pendingCommand
    }
}
