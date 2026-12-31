import SwiftUI

/// K9s-compatible node shell without creating an implicit privileged Pod.
/// The operator explicitly chooses a pre-existing, trusted DaemonSet and its
/// container; settings are scoped per active context and execution requires
/// explicit confirmation.
struct NodeShellView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let node: ResourceSummary
    @Binding var isPresented: Bool

    @State private var namespace = ""
    @State private var daemonSet = ""
    @State private var container = ""
    @State private var isResolving = false
    @State private var resolveTask: Task<Void, Never>?
    @State private var inlineError: String?
    @State private var terminalPresented = false
    @State private var target: NodeShellTarget?

    private var contextKeyPrefix: String {
        let raw = store.selectedContext?.name ?? "default"
        let safe = raw.replacing(/[^A-Za-z0-9._-]/, with: "_")
        return "nodeShell.ctx.\(safe)."
    }

    private var trimmedNamespace: String { namespace.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDaemonSet: String { daemonSet.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedContainer: String { container.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasInvalidNamespace: Bool {
        !trimmedNamespace.isEmpty && !NamespaceValidator.isValidDNS1123Label(trimmedNamespace)
    }

    private var configurationIsComplete: Bool {
        !trimmedNamespace.isEmpty
            && !hasInvalidNamespace
            && !trimmedDaemonSet.isEmpty
            && !trimmedContainer.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.isReadOnly {
                    Section {
                        Label("Read-only Mode blocks opening node shell terminals.", systemImage: "lock.fill")
                            .foregroundStyle(.orange)
                    }
                }

                if let inlineError {
                    Section {
                        Label(inlineError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }

                Section("Selected node") {
                    LabeledContent("Name", value: node.name)
                    Text("K9k will only resolve a running shell Pod scheduled on this exact node.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }

                Section("Trusted shell target") {
                    TextField("Namespace", text: $namespace, prompt: Text("e.g. platform-tools"))
                        .disabled(isResolving || store.isReadOnly)
                    if hasInvalidNamespace {
                        Label("Namespace “\(trimmedNamespace)” is not a valid DNS-1123 label.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextField("DaemonSet", text: $daemonSet, prompt: Text("e.g. node-shell"))
                        .disabled(isResolving || store.isReadOnly)
                    TextField("Container", text: $container, prompt: Text("e.g. shell"))
                        .disabled(isResolving || store.isReadOnly)
                    Text("Saved per active Kubernetes context. Choose a DaemonSet your team already deploys and trusts; K9k never creates a debug Pod or mounts host paths.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }

                Section("Safety checks") {
                    Label("Matches the configured DaemonSet controller UID", systemImage: "checkmark.shield")
                    Label("Is running on the selected node", systemImage: "checkmark.shield")
                    Label("Contains the configured regular container", systemImage: "checkmark.shield")
                    Label("Requires an explicit pods/exec authorization check", systemImage: "checkmark.shield")
                }

                if let target {
                    Section("Verified target") {
                        LabeledContent("Pod", value: target.pod)
                        LabeledContent("Namespace", value: target.namespace)
                        LabeledContent("DaemonSet", value: target.daemonSet)
                        LabeledContent("Container", value: target.container)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Node Shell")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        resolveTask?.cancel()
                        isPresented = false
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    HStack(spacing: 8) {
                        if isResolving { ProgressView().controlSize(.small) }
                        Button("Verify & Open Terminal") { resolveTarget() }
                            .disabled(store.isReadOnly || isResolving || !configurationIsComplete)
                    }
                }
            }
            .sheet(isPresented: $terminalPresented) {
                if let target { NodeShellTerminalSessionView(target: target) }
            }
        }
        .frame(minWidth: 580, minHeight: 520)
        .onAppear { loadContextPreferences() }
        .onDisappear { resolveTask?.cancel() }
    }

    private func loadContextPreferences() {
        let defaults = store.preferencesStore
        namespace = defaults.string(forKey: contextKeyPrefix + "namespace") ?? ""
        daemonSet = defaults.string(forKey: contextKeyPrefix + "daemonSet") ?? ""
        container = defaults.string(forKey: contextKeyPrefix + "container") ?? ""
    }

    private func persistContextPreferences() {
        guard store.canPersistPreferences else { return }
        let defaults = store.preferencesStore
        defaults.set(trimmedNamespace, forKey: contextKeyPrefix + "namespace")
        defaults.set(trimmedDaemonSet, forKey: contextKeyPrefix + "daemonSet")
        defaults.set(trimmedContainer, forKey: contextKeyPrefix + "container")
    }

    private func resolveTarget() {
        guard configurationIsComplete, !store.isReadOnly else { return }
        persistContextPreferences()
        isResolving = true
        inlineError = nil
        let configuredNamespace = trimmedNamespace
        let configuredDaemonSet = trimmedDaemonSet
        let configuredContainer = trimmedContainer
        resolveTask?.cancel()
        resolveTask = Task {
            defer { isResolving = false }
            let resolved = await store.resolveNodeShell(
                node: node.name,
                namespace: configuredNamespace,
                daemonSet: configuredDaemonSet,
                container: configuredContainer
            )
            guard !Task.isCancelled else { return }
            if let resolved {
                target = resolved
                terminalPresented = true
            } else if let error = store.errorMessage {
                inlineError = SensitiveMetadataRedactor.redactText(error)
                store.errorMessage = nil
            } else {
                inlineError = "Could not verify a running shell Pod matching that DaemonSet on node \(node.name)."
            }
        }
    }
}

private struct NodeShellTerminalSessionView: View {
    @Environment(ClusterStore.self) private var store
    let target: NodeShellTarget
    @State private var selectedContainer = ""
    @State private var access: AccessReview?
    @AppStorage("terminal.preferredShell") private var preferredShell = "/bin/sh"

    var body: some View {
        ExecTerminalSheetView(
            title: "Node Shell",
            subtitle: "\(target.node) · \(target.namespace)/\(target.pod) · \(target.container)",
            footerNote: "ANSI/VT terminal · direct Kubernetes exec into the verified trusted shell Pod",
            startButtonTitle: "Start Shell",
            access: access,
            missingNamespace: false,
            selectedContainer: $selectedContainer,
            showsShellControls: true,
            preferredShell: $preferredShell,
            shellAccessibilityLabel: "Shell program to execute in the trusted node shell Pod",
            confirmStartTitle: "Open privileged node shell?",
            confirmStartMessage: {
                let shell = ExecShellValidator.validatedProgram(preferredShell) ?? preferredShell
                return "K9k will execute “\(shell)” inside Pod \(target.namespace)/\(target.pod) (DaemonSet \(target.daemonSet), container \(target.container)) on node \(target.node)."
            }
        ) { sessionID, shellProgram in
            guard let shellProgram else { return }
            await store.openNodeShell(sessionID: sessionID, target: target, command: [shellProgram])
        }
        .onAppear {
            selectedContainer = target.container
        }
        .task {
            await store.updateNodeShellAccess(for: target)
            access = store.nodeShellAccess
        }
    }
}
