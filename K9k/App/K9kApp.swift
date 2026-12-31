import AppKit
import Darwin
import SwiftUI

@main
struct K9kApp: App {
    private static let preferredWorkspaceSize = NSSize(
        width: WorkspaceGeometry.minimumWindowSize.width,
        height: WorkspaceGeometry.minimumWindowSize.height
    )

    @State private var store = ClusterStore()

    init() {
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        WindowGroup("K9k", id: "workspace") {
            WorkspaceWindowRoot(
                store: store,
                preferredMinimumSize: Self.preferredWorkspaceSize
            )
        }
        .defaultSize(width: WorkspaceGeometry.defaultWindowWidth, height: WorkspaceGeometry.defaultWindowHeight)
        .commands {
            K9kWorkspaceCommands(store: store)
        }

        Settings {
            SettingsView()
                .environment(store)
                .defaultAppStorage(store.preferencesStore)
        }
    }
}

/// Gives each window its own `WorkspaceCommandRouter` registered via
/// `focusedSceneValue` so menu shortcuts always target the focused key window.
private struct WorkspaceWindowRoot: View {
    let store: ClusterStore
    let preferredMinimumSize: NSSize
    @State private var commandRouter = WorkspaceCommandRouter()

    var body: some View {
        K9kRootView()
            .environment(store)
            .environment(commandRouter)
            .focusedSceneValue(\.workspaceCommandRouter, commandRouter)
            .defaultAppStorage(store.preferencesStore)
            .background(
                WindowSizeConfigurator(
                    preferredMinimumSize: preferredMinimumSize,
                    isDisposableOnly: store.runtimeConfiguration.isDisposableOnly
                )
            )
    }
}

@MainActor
private struct K9kWorkspaceCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.workspaceCommandRouter) private var focusedRouter
    let store: ClusterStore

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Cluster Window") {
                openWindow(id: "workspace")
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandMenu("Cluster") {
            Menu("Switch Context") {
                if store.contexts.isEmpty {
                    Text("No Contexts Loaded")
                } else {
                    ForEach(store.contexts) { context in
                        let isActive = store.connectionState == .ready && store.selectedContext?.id == context.id
                        Button {
                            Task { await store.selectContext(context) }
                        } label: {
                            if isActive {
                                Label(context.name, systemImage: "checkmark")
                            } else {
                                Text(context.name)
                            }
                        }
                        .disabled(store.isSelectingContext)
                    }
                }
            }
            .disabled(store.contexts.isEmpty || store.isSelectingContext)

            Button("Manage Contexts…") {
                focusedRouter?.send(.openContextManager)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(focusedRouter == nil || store.contexts.isEmpty)

            Divider()

            Button("Choose Kubeconfig…") {
                focusedRouter?.send(.chooseKubeconfig)
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(focusedRouter == nil || store.isLoading || store.isSelectingContext)

            Button("Reload Kubeconfig") {
                Task { await store.reloadKubeconfig() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.isLoading || store.isSelectingContext)

            Divider()

            Button("Enter Namespace…") {
                focusedRouter?.send(.openCustomNamespace)
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Button("Reload Namespaces") {
                Task { await store.loadNamespaces() }
            }
            .disabled(!store.connectionState.isConnected)

            Divider()

            Toggle("Read-only Mode", isOn: Binding(
                get: { store.isReadOnly },
                set: { store.isReadOnly = $0 }
            ))
            .keyboardShortcut("l", modifiers: [.command, .option])

            Button("Check Access…") {
                focusedRouter?.send(.openAccessCheck)
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)
        }

        CommandMenu("Navigate") {
            Button("Open Command Palette…") {
                focusedRouter?.send(.openCommandPalette)
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(focusedRouter == nil)

            Button("Refresh") {
                focusedRouter?.requestRefresh()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(focusedRouter == nil || store.isLoading || store.isSelectingContext)

            Button(focusedRouter?.filterMenuTitle ?? "Filter Resources") {
                focusedRouter?.requestFilterFocus()
            }
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel(focusedRouter?.filterAccessibilityLabel ?? "Filter resources")
            .accessibilityHint(focusedRouter?.filterAccessibilityHint ?? "Focuses the resource table filter field")
            .accessibilityIdentifier(focusedRouter?.filterAccessibilityIdentifier ?? "command.filterResources")
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Button("Kubernetes Selectors…") {
                focusedRouter?.send(.openSelectors)
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Divider()

            Button("Toggle Inspector") {
                focusedRouter?.send(.toggleInspector)
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(focusedRouter == nil)

            Button("Inspector: Overview") {
                focusedRouter?.send(.selectInspectorSection(.overview))
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Button("Inspector: Events") {
                focusedRouter?.send(.selectInspectorSection(.events))
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Button("Inspector: Raw JSON") {
                focusedRouter?.send(.selectInspectorSection(.raw))
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Button("Inspector: Metadata") {
                focusedRouter?.send(.selectInspectorSection(.metadata))
            }
            .keyboardShortcut("4", modifiers: .command)
            .disabled(focusedRouter == nil || !store.connectionState.isConnected)

            Divider()

            Button("View Pod Logs") {
                focusedRouter?.send(.openLogs)
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(focusedRouter == nil || !store.isSelectedResourcePod)

            Divider()

            Button("Go Back") {
                Task { await store.navigateBack() }
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!store.canNavigateBack)

            Button("Go Forward") {
                Task { await store.navigateForward() }
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!store.canNavigateForward)
        }

        CommandGroup(replacing: .help) {
            Button("K9k Keyboard & Navigation Help") {
                focusedRouter?.send(.openNavigationHelp)
            }
            .keyboardShortcut("?", modifiers: .command)
            .disabled(focusedRouter == nil)
        }
    }
}
