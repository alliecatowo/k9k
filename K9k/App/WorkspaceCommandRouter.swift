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
        case focusFilter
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

    private(set) var pendingCommand: Command?
    private(set) var dispatchCount = 0

    func send(_ command: Command) {
        pendingCommand = command
        dispatchCount &+= 1
    }

    func consume() -> Command? {
        defer { pendingCommand = nil }
        return pendingCommand
    }
}
