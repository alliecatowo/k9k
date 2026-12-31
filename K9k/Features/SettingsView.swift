import SwiftUI

struct SettingsView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var editorFile = "aliases"
    @State private var editorPresented = false
    @State private var defaultNamespace = ""
    @State private var namespaceConfirmation = false
    @State private var contextManagerPresented = false

    private var secondaryTextColor: Color {
        ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
    }

    private var warningTextColor: Color {
        colorSchemeContrast == .increased ? .primary : ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)
    }

    private var positiveTextColor: Color {
        colorSchemeContrast == .increased ? .primary : ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme)
    }

    private func defaultNamespaceOptions(for context: KubeContext) -> [String] {
        var seen = Set<String>()
        var options: [String] = []
        func appendIfValid(_ candidate: String?) {
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  trimmed != NamespaceSelection.all,
                  seen.insert(trimmed).inserted else { return }
            options.append(trimmed)
        }
        appendIfValid(context.namespace)
        appendIfValid(defaultNamespace)
        for namespace in store.orderedNamespaces {
            appendIfValid(namespace)
        }
        for namespace in store.namespaces {
            appendIfValid(namespace)
        }
        return options
    }

    var body: some View {
        @Bindable var store = store
        Form {
            Toggle("Read-only Mode", isOn: $store.isReadOnly)
                .accessibilityHint("Blocks mutating Kubernetes operations locally and in k9k-core while keeping inspection and context switching available")
                .accessibilityIdentifier("settings.readOnlyToggle")

            Section {
                LabeledContent("Source", value: store.kubeconfigStatus?.sourceDisplayName ?? (store.isDisposableOnly ? "Disposable session (isolated)" : "Default (~/.kube/config)"))
                    .accessibilityIdentifier("settings.kubeconfigSource")
                LabeledContent("Path") {
                    let envPath = ProcessInfo.processInfo.environment["KUBECONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nonEmptyEnvPath = (envPath?.isEmpty == false) ? envPath : nil
                    let fallbackPath = store.isDisposableOnly
                        ? (store.explicitKubeconfigPath ?? "No disposable kubeconfig selected")
                        : (nonEmptyEnvPath ?? "~/.kube/config")
                    let rawPrimary = store.kubeconfigStatus?.primaryPathDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
                    let effectivePath = (rawPrimary?.isEmpty == false) ? rawPrimary! : fallbackPath
                    let pathDisplay = SensitiveMetadataRedactor.redactDiagnosticPath(effectivePath)
                    Text(pathDisplay)
                        .font(.caption.monospaced())
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(pathDisplay)
                        .accessibilityLabel("Kubeconfig path")
                        .accessibilityValue(pathDisplay)
                        .accessibilityIdentifier("settings.kubeconfigPath")
                }
                LabeledContent("Status") {
                    Label(store.connectionState.sidebarStatusTitle, systemImage: store.connectionState.sidebarStatusSymbol)
                        .accessibilityIdentifier("settings.kubeconfigStatus")
                }
                if let rawError = store.kubeconfigStatus?.error, !rawError.isEmpty {
                    let redactedError = SensitiveMetadataRedactor.redactDiagnosticText(rawError)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warningTextColor)
                            .accessibilityHidden(true)
                        Text(redactedError)
                            .font(.caption)
                            .foregroundStyle(warningTextColor)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.orange.opacity(colorSchemeContrast == .increased ? 0.18 : 0.08))
                    )
                    .overlay {
                        if colorSchemeContrast == .increased {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Kubeconfig diagnostic: \(redactedError)")
                    .accessibilityIdentifier("settings.kubeconfigError")
                }
                HStack(spacing: 8) {
                    Button("Choose Kubeconfig…") {
                        if let path = KubeconfigFilePicker.chooseFile() {
                            Task { await store.reloadKubeconfig(path: path) }
                        }
                    }
                    .disabled(store.isLoading || store.isSelectingContext)
                    .accessibilityHint("Binds K9k to a chosen kubeconfig file without copying credentials")
                    .accessibilityIdentifier("settings.chooseKubeconfigButton")
                    Button("Reload Kubeconfig") {
                        Task { await store.reloadKubeconfig() }
                    }
                    .disabled(store.isLoading || store.isSelectingContext)
                    .accessibilityHint("Re-reads kubeconfig from disk and refreshes connection diagnostics")
                    .accessibilityIdentifier("settings.reloadKubeconfigButton")
                    if store.explicitKubeconfigPath != nil && !store.isDisposableOnly {
                        Button("Use Default") {
                            Task { await store.reloadKubeconfig(useDefault: true) }
                        }
                        .disabled(store.isLoading || store.isSelectingContext)
                        .accessibilityHint("Returns K9k to the default kubeconfig path")
                        .accessibilityIdentifier("settings.useDefaultKubeconfigButton")
                    }
                }
                if store.isDisposableOnly {
                    Label("Disposable-only session active: personal settings and ~/.kube/config are never read or modified.", systemImage: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.disposableNotice")
                }
            } header: {
                Text("Kubeconfig")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.section.kubeconfig")
            }

            Section {
                if let context = store.selectedContext {
                    LabeledContent("Context") {
                        Text(context.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(context.name)
                            .accessibilityIdentifier("settings.activeContextName")
                    }
                    LabeledContent("Cluster") {
                        Text(context.cluster.isEmpty ? "—" : context.cluster)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(context.cluster)
                            .accessibilityIdentifier("settings.activeContextCluster")
                    }
                    Picker("Default namespace", selection: $defaultNamespace) {
                        Text("Kubernetes default").tag("")
                        ForEach(defaultNamespaceOptions(for: context), id: \.self) { Text($0).tag($0) }
                    }
                    .accessibilityHint("Chooses the default namespace to save for the active kubeconfig context")
                    .accessibilityIdentifier("settings.defaultNamespacePicker")
                    Button("Save Default Namespace…") { namespaceConfirmation = true }
                        .disabled(defaultNamespace == (context.namespace ?? "") || store.isReadOnly)
                        .accessibilityHint(store.isReadOnly ? "Unavailable while Read-only Mode is enabled" : "Confirms saving only this context's default namespace to kubeconfig")
                        .accessibilityIdentifier("settings.saveDefaultNamespaceButton")
                    Text("This writes only the selected context's default namespace to kubeconfig. Cluster endpoints and credentials are never displayed or modified.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No active Kubernetes context is connected. Choose a context below or reload kubeconfig.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Active kubectl context")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.section.activeContext")
            }

            Section {
                if let rawSelectionError = store.contextSelectionError, !rawSelectionError.isEmpty {
                    let selectionError = SensitiveMetadataRedactor.redactDiagnosticText(rawSelectionError)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(warningTextColor)
                            .accessibilityHidden(true)
                        Text(selectionError)
                            .font(.caption)
                            .foregroundStyle(warningTextColor)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss") { store.contextSelectionError = nil }
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityLabel("Dismiss context selection error")
                            .accessibilityIdentifier("settings.dismissContextSelectionErrorButton")
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.orange.opacity(colorSchemeContrast == .increased ? 0.18 : 0.08))
                    )
                    .overlay {
                        if colorSchemeContrast == .increased {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Context selection error")
                    .accessibilityIdentifier("settings.contextSelectionError")
                }
                ForEach(store.contexts) { context in
                    let isActive = store.connectionState == .ready && store.selectedContext?.id == context.id
                    let isInvalidCurrent = store.connectionState == .invalidContext && store.kubeconfigStatus?.currentContext == context.name
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.name)
                                .fontWeight(isActive ? .semibold : .regular)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(context.name)
                            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)\(context.namespace.flatMap { $0.isEmpty ? nil : " · Namespace: \($0)" } ?? "")")
                                .font(.caption)
                                .foregroundStyle(secondaryTextColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if isActive {
                            Label("Active", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(positiveTextColor)
                                .fixedSize()
                                .accessibilityLabel("Active context")
                        } else if isInvalidCurrent {
                            Label("Invalid", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(warningTextColor)
                                .fixedSize()
                                .accessibilityLabel("Invalid current context")
                        } else {
                            Button("Use") { Task { await store.selectContext(context) } }
                                .disabled(store.isSelectingContext)
                                .fixedSize()
                                .accessibilityLabel("Use context \(context.name)")
                                .accessibilityHint("Connects K9k to Kubernetes context \(context.name)")
                        }
                    }
                }
                Button("Manage Contexts…") {
                    if accessibilityReduceMotion {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { contextManagerPresented = true }
                    } else {
                        contextManagerPresented = true
                    }
                }
                .disabled(store.contexts.isEmpty)
                .accessibilityHint("Opens graphical context reference management without displaying credentials")
                .accessibilityIdentifier("settings.manageContextsButton")
                Text("Credentials remain in kubeconfig and are never displayed by K9k.")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Kubernetes Contexts")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.section.contexts")
            }

            Section {
                if store.favoriteNamespaces.isEmpty {
                    Text("Choose a namespace, then use the Namespace toolbar menu to add it here.")
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(store.favoriteNamespaces, id: \.self) { namespace in
                        HStack {
                            Text(namespace)
                            Spacer()
                            Button("Remove") { store.toggleFavoriteNamespace(namespace) }
                                .accessibilityLabel("Remove favourite namespace \(namespace)")
                                .accessibilityHint("Removes \(namespace) from favourite namespaces")
                        }
                    }
                }
            } header: {
                Text("Namespace favourites")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.section.favoriteNamespaces")
            }

            ImageScanSettingsSection()

            Section {
                if let config = store.k9sConfig {
                    let redactedDirectory = SensitiveMetadataRedactor.redactDiagnosticPath(config.directory)
                    LabeledContent("Configuration directory") {
                        Text(redactedDirectory)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(redactedDirectory)
                            .accessibilityIdentifier("settings.k9sConfigDirectory")
                    }
                    LabeledContent("Aliases", value: "\(config.aliases.count)")
                    LabeledContent("Hotkeys", value: "\(config.hotkeys.count)")
                    LabeledContent("Custom views", value: "\(config.views.count)")
                    LabeledContent("Custom jumps", value: "\(config.jumps.count)")
                    LabeledContent("Plugin declarations", value: "\(config.plugins.count)")
                    ForEach(config.files.keys.sorted(), id: \.self) { key in
                        if let file = config.files[key] {
                            let statusValue = file.present
                                ? (file.error.map { SensitiveMetadataRedactor.redactDiagnosticText($0) } ?? "Loaded")
                                : "Not present"
                            HStack {
                                LabeledContent(key.capitalized, value: statusValue)
                                Spacer()
                                Button("Edit") {
                                    editorFile = key
                                    editorPresented = true
                                }
                                .disabled(store.isReadOnly)
                                .help(store.isReadOnly
                                    ? "Editing K9s configuration is unavailable while Read-only Mode is enabled"
                                    : "Opens the K9s \(key) configuration editor")
                                .accessibilityLabel("Edit K9s \(key) file")
                                .accessibilityHint(store.isReadOnly
                                    ? "Unavailable while Read-only Mode is enabled"
                                    : "Opens the K9s \(key) configuration editor")
                            }
                        }
                    }
                    Button("Reload K9s Configuration") { Task { await store.loadK9sConfig() } }
                        .accessibilityIdentifier("settings.reloadK9sConfigButton")
                } else {
                    Text("K9s configuration is optional and could not be read.")
                        .foregroundStyle(secondaryTextColor)
                    Button("Reload K9s Configuration") { Task { await store.loadK9sConfig() } }
                        .accessibilityIdentifier("settings.reloadK9sConfigButton")
                }
            } header: {
                Text("K9s compatibility")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.section.k9sCompatibility")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 620)
        .sheet(isPresented: $editorPresented) { K9sConfigEditorView(name: editorFile) }
        .sheet(isPresented: $contextManagerPresented) { KubeconfigContextManagerView(isPresented: $contextManagerPresented) }
        .task(id: "\(store.selectedContext?.id ?? "")|\(store.selectedContext?.namespace ?? "")") {
            defaultNamespace = store.selectedContext?.namespace ?? ""
        }
        .confirmationDialog("Save default namespace?", isPresented: $namespaceConfirmation, titleVisibility: .visible) {
            Button("Save to Kubeconfig") { Task { _ = await store.updateActiveContextNamespace(defaultNamespace) } }
        } message: {
            Text("K9k will update the default namespace for \(store.selectedContext?.name ?? "the active context") in your kubeconfig.")
        }
    }
}
