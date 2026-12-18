import SwiftUI
import AppKit

@main
struct K9kApp: App {
    // The browser, operational sidebar, and inspector all carry information
    // that should stay readable at once. The AppKit configurator treats this
    // as a preferred minimum when the current display can accommodate it and
    // yields to the visible frame on compact or newly attached displays.
    private static let preferredWorkspaceSize = NSSize(
        width: WorkspaceGeometry.minimumWindowSize.width,
        height: WorkspaceGeometry.minimumWindowSize.height
    )

    @State private var store = ClusterStore()
    @State private var commandRouter = WorkspaceCommandRouter()

    var body: some Scene {
        WindowGroup("K9k", id: "workspace") {
            K9kRootView()
                .environment(store)
                .environment(commandRouter)
                .defaultAppStorage(store.preferencesStore)
                .background(WindowSizeConfigurator(preferredMinimumSize: Self.preferredWorkspaceSize))
        }
        .defaultSize(width: WorkspaceGeometry.defaultWindowWidth, height: 800)
        .commands {
            K9kWorkspaceCommands(store: store, commandRouter: commandRouter)
        }

        Settings {
            SettingsView()
                .environment(store)
                .defaultAppStorage(store.preferencesStore)
        }
    }
}

@MainActor
private struct K9kWorkspaceCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let store: ClusterStore
    let commandRouter: WorkspaceCommandRouter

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
                commandRouter.send(.openContextManager)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(store.contexts.isEmpty)

            Divider()

            Button("Choose Kubeconfig…") {
                commandRouter.send(.chooseKubeconfig)
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(store.isLoading || store.isSelectingContext)

            Button("Reload Kubeconfig") {
                Task { await store.reloadKubeconfig() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.isLoading || store.isSelectingContext)

            Divider()

            Button("Enter Namespace…") {
                commandRouter.send(.openCustomNamespace)
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(!store.connectionState.isConnected)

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
                commandRouter.send(.openAccessCheck)
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(!store.connectionState.isConnected)
        }

        CommandMenu("Navigate") {
            Button("Open Command Palette…") {
                commandRouter.send(.openCommandPalette)
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("Refresh") {
                commandRouter.send(.refresh)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(store.isLoading || store.isSelectingContext)

            Button(commandRouter.filterMenuTitle) {
                commandRouter.requestFilterFocus()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!store.connectionState.isConnected)

            Button("Kubernetes Selectors…") {
                commandRouter.send(.openSelectors)
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(!store.connectionState.isConnected)

            Divider()

            Button("Toggle Inspector") {
                commandRouter.send(.toggleInspector)
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            Button("Inspector: Overview") {
                commandRouter.send(.selectInspectorSection(.overview))
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!store.connectionState.isConnected)

            Button("Inspector: Events") {
                commandRouter.send(.selectInspectorSection(.events))
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!store.connectionState.isConnected)

            Button("Inspector: Raw JSON") {
                commandRouter.send(.selectInspectorSection(.raw))
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(!store.connectionState.isConnected)

            Button("Inspector: Metadata") {
                commandRouter.send(.selectInspectorSection(.metadata))
            }
            .keyboardShortcut("4", modifiers: .command)
            .disabled(!store.connectionState.isConnected)

            Divider()

            Button("View Pod Logs") {
                commandRouter.send(.openLogs)
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(!store.isSelectedResourcePod)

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
                commandRouter.send(.openNavigationHelp)
            }
            .keyboardShortcut("?", modifiers: .command)
        }
    }
}
