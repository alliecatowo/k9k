import SwiftUI

/// Graphical context management deliberately works at the context-reference
/// layer only. It never reads or writes cluster endpoints, certificate data, or
/// user credentials from kubeconfig.
struct KubeconfigContextManagerView: View {
    fileprivate enum ContextReadinessKind: Equatable {
        case active
        case ready
        case namespaceWarning
        case brokenReferences
        case disposableBlocked
        case invalidCurrent
        case unchecked
    }

    private enum ContextFilterScope: String, CaseIterable, Identifiable {
        case all = "All"
        case selectable = "Selectable"
        case attention = "Attention"

        var id: String { rawValue }
    }

    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Binding var isPresented: Bool
    @State private var selectedContextID: KubeContext.ID?
    @State private var searchText = ""
    @State private var filterScope: ContextFilterScope = .all
    @State private var renamedContext = ""
    @State private var copiedContextName = ""
    @State private var copiedContextNamespace = ""
    @State private var confirmRename = false
    @State private var confirmCopy = false
    @State private var confirmDelete = false
    @State private var isWorking = false
    @State private var inlineError: String?
    @State private var inspection: KubeconfigContextInspection?
    @State private var inspectionsByContextID: [KubeContext.ID: KubeconfigContextInspection] = [:]
    @State private var isInspecting = false

    private static let maximumPreInspectedContexts = 30

    private var secondaryTextColor: Color {
        ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
    }

    private var warningTextColor: Color {
        ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)
    }

    private var selectedContext: KubeContext? {
        store.contexts.first(where: { $0.id == selectedContextID })
    }

    private var selectedInspection: KubeconfigContextInspection? {
        guard let selectedContext else { return nil }
        return inspectionsByContextID[selectedContext.id] ?? inspection
    }

    private var contextListFingerprint: String {
        let source = store.kubeconfigStatus?.source ?? ""
        let path = store.explicitKubeconfigPath ?? ""
        let names = store.contexts.map { "\($0.name)|\($0.cluster)|\($0.user)|\($0.namespace ?? "")|\($0.active)" }.joined(separator: ";")
        return "\(store.contextSessionGeneration)|\(source)|\(path)|\(store.connectionState)|\(names)"
    }

    private var filteredContexts: [KubeContext] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.contexts.filter { context in
            let readiness = readiness(for: context)
            switch filterScope {
            case .all:
                break
            case .selectable:
                if readiness == .brokenReferences || readiness == .disposableBlocked || readiness == .invalidCurrent {
                    return false
                }
            case .attention:
                if readiness == .active || readiness == .ready || readiness == .unchecked {
                    return false
                }
            }
            guard !query.isEmpty else { return true }
            return context.name.lowercased().contains(query)
                || context.cluster.lowercased().contains(query)
                || context.user.lowercased().contains(query)
                || (context.namespace?.lowercased().contains(query) == true)
        }
    }

    private var attentionContextCount: Int {
        store.contexts.filter { context in
            switch readiness(for: context) {
            case .brokenReferences, .disposableBlocked, .invalidCurrent, .namespaceWarning:
                return true
            case .active, .ready, .unchecked:
                return false
            }
        }.count
    }

    private var duplicateNamespaceChoices: [String] {
        var names = Set(store.namespaces.filter { $0 != NamespaceSelection.all && !$0.isEmpty })
        if let ctxNS = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines), !ctxNS.isEmpty {
            names.insert(ctxNS)
        }
        return names.sorted()
    }

    private var trimmedRenamedContext: String {
        renamedContext.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedCopiedContextName: String {
        copiedContextName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedCopiedNamespace: String {
        copiedContextNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isCopiedNamespaceValid: Bool {
        trimmedCopiedNamespace.isEmpty || NamespaceValidator.isValidDNS1123Label(trimmedCopiedNamespace)
    }

    private func isRenameNameCollision(for context: KubeContext) -> Bool {
        !trimmedRenamedContext.isEmpty
            && trimmedRenamedContext != context.name
            && store.contexts.contains(where: { $0.name == trimmedRenamedContext })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Kubeconfig Contexts").font(.headline)
                    Text("Inspect readiness, switch contexts, or manage saved references without exposing credentials.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                }
                Spacer()
                Button {
                    reloadKubeconfig()
                } label: {
                    Label("Reload Kubeconfig", systemImage: "arrow.clockwise")
                }
                .disabled(isWorking || store.isSelectingContext || store.isLoading)
                .help("Re-read kubeconfig from disk and recheck context references")
                .accessibilityIdentifier("contextManager.reloadButton")
                Button("Close") { dismissManager() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            if let inlineError, !inlineError.isEmpty {
                let redacted = SensitiveMetadataRedactor.redactDiagnosticText(inlineError)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(warningTextColor)
                        .accessibilityHidden(true)
                    Text(redacted)
                        .font(.caption)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { self.inlineError = nil }
                        .controlSize(.small)
                        .fixedSize()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                .accessibilityIdentifier("contextManager.inlineError")
                Divider()
            } else if let selectionError = store.contextSelectionError, !selectionError.isEmpty {
                let redactedSelectionError = SensitiveMetadataRedactor.redactDiagnosticText(selectionError)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(warningTextColor)
                        .accessibilityHidden(true)
                    Text(redactedSelectionError)
                        .font(.caption)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Reload Kubeconfig") { reloadKubeconfig() }
                        .controlSize(.small)
                        .disabled(isWorking || store.isSelectingContext || store.isLoading)
                        .fixedSize()
                    Button("Dismiss") { store.contextSelectionError = nil }
                        .controlSize(.small)
                        .fixedSize()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                .accessibilityIdentifier("contextManager.selectionError")
                Divider()
            } else if store.connectionState != .ready, let diagnostic = store.connectionDiagnostic {
                let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(warningTextColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SensitiveMetadataRedactor.redactDiagnosticText(diagnostic.title))
                            .font(.caption.weight(.semibold))
                        if !guidance.isEmpty, guidance.caseInsensitiveCompare(diagnostic.title) != .orderedSame {
                            Text(SensitiveMetadataRedactor.redactDiagnosticText(guidance))
                                .font(.caption)
                                .foregroundStyle(secondaryTextColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if diagnostic.canRetry {
                        Button("Retry") { reloadKubeconfig() }
                            .controlSize(.small)
                            .disabled(isWorking || store.isSelectingContext || store.isLoading)
                            .fixedSize()
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                .accessibilityIdentifier("contextManager.connectionDiagnostic")
                Divider()
            }

            HSplitView {
                contextListColumn
                    .frame(minWidth: 280, idealWidth: 330)

                Group {
                    if let context = selectedContext {
                        contextDetailForm(for: context)
                    } else {
                        ContentUnavailableView("No Context Selected", systemImage: "server.rack", description: Text("Choose a kubeconfig context to inspect its status and saved references."))
                    }
                }
                .frame(minWidth: 390)
            }
        }
        .frame(minWidth: 740, minHeight: 500)
        .onExitCommand { dismissManager() }
        .onAppear { selectInitialContext() }
        .onChange(of: store.contextSessionGeneration) { _, _ in
            inspectionsByContextID.removeAll()
            inspection = nil
        }
        .onChange(of: selectedContextID) { _, _ in
            renamedContext = selectedContext?.name ?? ""
            copiedContextName = ""
            copiedContextNamespace = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            inspection = selectedContext.flatMap { inspectionsByContextID[$0.id] }
        }
        .onChange(of: filteredContexts.map(\.id)) { _, ids in
            if let current = selectedContextID, !ids.contains(current) {
                selectedContextID = ids.first
            }
        }
        .task(id: selectedContextID) {
            await refreshInspection(for: selectedContext)
        }
        .task(id: contextListFingerprint) {
            await preInspectContexts()
        }
        .confirmationDialog(
            "Rename context “\(selectedContext?.name ?? "")” to “\(trimmedRenamedContext)”?",
            isPresented: $confirmRename,
            titleVisibility: .visible
        ) {
            Button("Rename") { rename() }
        } message: {
            Text("K9k will rename only the context reference in kubeconfig. Cluster endpoints and credentials are unchanged.")
        }
        .confirmationDialog("Duplicate kubeconfig context?", isPresented: $confirmCopy, titleVisibility: .visible) {
            Button("Duplicate Context") { copy() }
        } message: {
            Text("K9k will create \(trimmedCopiedContextName) using \(selectedContext?.name ?? "the selected context")'s saved cluster and user references. Credentials and endpoint settings are unchanged.")
        }
        .confirmationDialog(
            "Delete context “\(selectedContext?.name ?? "")”?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Context", role: .destructive) { delete() }
        } message: {
            Text("K9k will remove inactive context reference “\(selectedContext?.name ?? "")” from kubeconfig. It will not remove its cluster or user credentials.")
        }
    }

    private func dismissManager() {
        if accessibilityReduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { isPresented = false }
        } else {
            isPresented = false
        }
    }

    private var contextListColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(secondaryTextColor)
                        .accessibilityHidden(true)
                    TextField("Filter contexts, cluster, user, namespace…", text: $searchText)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("contextManager.searchField")
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(secondaryTextColor)
                        }
                        .buttonStyle(.plain)
                        .help("Clear context filter")
                        .accessibilityLabel("Clear context filter")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                if store.contexts.count > 1 {
                    Picker("Context status filter", selection: $filterScope) {
                        ForEach(ContextFilterScope.allCases) { scope in
                            Text(scope.rawValue).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .accessibilityIdentifier("contextManager.filterScope")
                }

                HStack {
                    Text(contextCountSummary)
                        .font(.caption2)
                        .foregroundStyle(secondaryTextColor)
                    Spacer()
                    if attentionContextCount > 0 {
                        Label("\(attentionContextCount) need attention", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(warningTextColor)
                    }
                }
                if store.contexts.count > Self.maximumPreInspectedContexts {
                    Text("Pre-checked first \(Self.maximumPreInspectedContexts) of \(store.contexts.count) contexts; select any row to inspect.")
                        .font(.caption2)
                        .foregroundStyle(secondaryTextColor)
                }
            }
            .padding(10)
            Divider()

            if store.contexts.isEmpty {
                ContentUnavailableView(
                    "No Saved Contexts",
                    systemImage: "server.rack",
                    description: Text("Load or reload a kubeconfig file to inspect and manage contexts.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredContexts.isEmpty {
                VStack(spacing: 10) {
                    ContentUnavailableView(
                        "No Matching Contexts",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("No saved contexts match the current search or status filter.")
                    )
                    Button("Clear Filter") {
                        searchText = ""
                        filterScope = .all
                    }
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List(filteredContexts, selection: $selectedContextID) { context in
                    ContextManagerRow(
                        context: context,
                        state: readiness(for: context),
                        isDisposablePolicyBlocked: isDisposablePolicyBlocked
                    )
                    .tag(context.id)
                }
            }
        }
    }

    private var contextCountSummary: String {
        if filteredContexts.count == store.contexts.count {
            return "\(store.contexts.count) context\(store.contexts.count == 1 ? "" : "s")"
        }
        return "\(filteredContexts.count) of \(store.contexts.count) contexts"
    }

    @ViewBuilder
    private func contextDetailForm(for context: KubeContext) -> some View {
        let state = readiness(for: context)
        let isBlockedOrBroken = state == .brokenReferences || state == .disposableBlocked || state == .invalidCurrent
        let renameCollision = isRenameNameCollision(for: context)
        let copyCollision = !trimmedCopiedContextName.isEmpty && store.contexts.contains(where: { $0.name == trimmedCopiedContextName })

        Form {
            Section("Context") {
                contextReadinessCallout(for: context, state: state, inspection: selectedInspection)
                LabeledContent("Cluster", value: context.cluster.isEmpty ? "None" : context.cluster)
                LabeledContent("User", value: context.user.isEmpty ? "None" : context.user)
                LabeledContent("Default namespace", value: context.namespace.flatMap { $0.isEmpty ? nil : $0 } ?? "Kubernetes default")
                if isConnectedActive(context) {
                    LabeledContent("Active session namespace", value: store.selectedNamespace)
                }

                VStack(alignment: .leading, spacing: 6) {
                    WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        useContextButton(for: context, prominent: !isBlockedOrBroken)
                        if isBlockedOrBroken || store.connectionState != .ready {
                            Button("Reload Kubeconfig") { reloadKubeconfig() }
                                .disabled(isWorking || store.isSelectingContext || store.isLoading)
                        }
                    }
                    if isBlockedOrBroken {
                        Text(state == .disposableBlocked
                            ? "Blocked by disposable-only policy. Choose a loopback HTTPS disposable context instead."
                            : "This context has unresolved kubeconfig references. Fix the kubeconfig file and reload, or select a ready context.")
                            .font(.caption)
                            .foregroundStyle(state == .brokenReferences
                                ? ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme)
                                : warningTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if store.isReadOnly {
                        Text("Switching contexts remains available in Read-only Mode.")
                            .font(.caption)
                            .foregroundStyle(secondaryTextColor)
                    }
                }
            }
            Section("Reference relationships") {
                KubeconfigReferenceGraph(
                    inspection: selectedInspection,
                    isLoading: isInspecting && selectedInspection == nil,
                    refresh: { Task { await refreshInspection(for: context) } },
                    reloadKubeconfig: { reloadKubeconfig() }
                )
            }
            Section("Rename") {
                TextField("Context name", text: $renamedContext)
                    .disabled(isWorking || store.isReadOnly)
                if renameCollision {
                    Text("A context named “\(trimmedRenamedContext)” already exists.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                }
                Button("Rename…") { confirmRename = true }
                    .disabled(isWorking || trimmedRenamedContext.isEmpty || trimmedRenamedContext == context.name || renameCollision || store.isReadOnly)
            }
            Section("Duplicate") {
                TextField("New context name", text: $copiedContextName)
                    .disabled(isWorking || store.isReadOnly)
                if copyCollision {
                    Text("A context named “\(trimmedCopiedContextName)” already exists.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                }
                HStack(spacing: 8) {
                    TextField("Default namespace (optional)", text: $copiedContextNamespace)
                        .disabled(isWorking || store.isReadOnly)
                    if !duplicateNamespaceChoices.isEmpty {
                        Menu("Existing") {
                            Button("Kubernetes default") { copiedContextNamespace = "" }
                            Divider()
                            ForEach(duplicateNamespaceChoices, id: \.self) { ns in
                                Button(ns) { copiedContextNamespace = ns }
                            }
                        }
                        .fixedSize()
                        .disabled(isWorking || store.isReadOnly)
                    }
                }
                if !isCopiedNamespaceValid {
                    Text("Namespace names must be valid DNS-1123 labels (lowercase letters, digits, hyphens, 1–63 chars).")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                }
                Button("Duplicate Context…") { confirmCopy = true }
                    .disabled(isWorking || trimmedCopiedContextName.isEmpty || trimmedCopiedContextName == context.name || copyCollision || !isCopiedNamespaceValid || store.isReadOnly)
                Text("The new context keeps this context's cluster and user references. Credentials and endpoint settings are not displayed or changed.")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
            }
            Section("Remove") {
                Button("Delete Inactive Context…", role: .destructive) { confirmDelete = true }
                    .disabled(isWorking || context.active || store.isReadOnly)
                if context.active {
                    Text("Select another context before this one can be removed.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func useContextButton(for context: KubeContext, prominent: Bool) -> some View {
        let label = isConnectedActive(context) ? "Connected" : "Use Context"
        if prominent {
            Button(label) { selectContext(context) }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking || store.isSelectingContext || isConnectedActive(context))
        } else {
            Button(label) { selectContext(context) }
                .buttonStyle(.bordered)
                .disabled(isWorking || store.isSelectingContext || isConnectedActive(context))
        }
    }

    private func selectContext(_ context: KubeContext) {
        guard !isWorking else { return }
        inlineError = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            await store.selectContext(context)
            if store.connectionState == .ready, store.selectedContext?.id == context.id {
                dismissManager()
            } else if let err = store.contextSelectionError, !err.isEmpty {
                inlineError = err
            }
        }
    }

    @ViewBuilder
    private func contextReadinessCallout(
        for context: KubeContext,
        state: ContextReadinessKind,
        inspection: KubeconfigContextInspection?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch state {
            case .active:
                Label("Connected & Active", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme))
                if store.namespaceDiagnostic?.category == .forbidden {
                    Text("Namespace-scoped context: cluster-wide namespace listing is denied; browsing is scoped to “\(store.selectedNamespace)”. Use the Namespace menu to enter another permitted namespace.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let ns = context.namespace, !ns.isEmpty {
                    Text("Default namespace “\(ns)” is configured in kubeconfig. Active session scope is “\(store.selectedNamespace)”.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Connected to this context. Narrow scope to a single namespace from the Namespace menu when using least-privilege roles.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .ready:
                Label("Ready to Connect", systemImage: "checkmark.circle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme))
                if let ns = context.namespace, !ns.isEmpty {
                    Text("All saved references resolve. Connecting opens directly in namespace “\(ns)” (suited for least-privilege namespace-scoped roles).")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("All saved references resolve. No default namespace is set, so K9k starts in All Namespaces until you pick or enter a namespace.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .namespaceWarning:
                Label("Ready with Default Namespace Warning", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(warningTextColor)
                Text("Cluster and user references resolve, but default namespace “\(context.namespace ?? "")” is not a valid DNS-1123 label. Duplicate this context with a valid namespace or enter one after connecting.")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            case .disposableBlocked:
                Label("Blocked by Disposable-Only Policy", systemImage: "shield.slash.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(warningTextColor)
                let blockedMessage = inspection?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })?.message
                    ?? store.kubeconfigStatus?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })?.message
                    ?? "Disposable-only mode permits only explicit loopback HTTPS endpoints (127.0.0.1 or ::1) without proxies, exec auth, or external credential files."
                Text(SensitiveMetadataRedactor.redactDiagnosticText(blockedMessage))
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            case .brokenReferences, .invalidCurrent:
                Label("Broken Kubeconfig References", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                let issues = inspection?.diagnostics.filter { $0.severity == "error" }.map { SensitiveMetadataRedactor.redactDiagnosticText($0.message) } ?? []
                if !issues.isEmpty {
                    Text(issues.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("One or more cluster or user references for “\(context.name)” are missing or invalid in kubeconfig.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .unchecked:
                Label("Saved Kubeconfig Context", systemImage: "server.rack")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(secondaryTextColor)
                if let ns = context.namespace, !ns.isEmpty {
                    Text("Default namespace: “\(ns)”. Checking saved cluster and user references…")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("contextManager.readinessCallout")
    }

    private func readiness(for context: KubeContext) -> ContextReadinessKind {
        if isConnectedActive(context) {
            return .active
        }
        if let inspected = inspectionsByContextID[context.id] {
            if inspected.diagnostics.contains(where: { $0.code == "disposable_policy_blocked" }) {
                return .disposableBlocked
            }
            if inspected.hasErrors {
                return .brokenReferences
            }
            if inspected.diagnostics.contains(where: { $0.code == "namespace_invalid" }) {
                return .namespaceWarning
            }
            return .ready
        }
        if isInvalidCurrent(context) {
            return isDisposablePolicyBlocked ? .disposableBlocked : .invalidCurrent
        }
        return .unchecked
    }

    private var isDisposablePolicyBlocked: Bool {
        store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "disposable_policy_blocked" }) == true
    }

    private func isConnectedActive(_ context: KubeContext) -> Bool {
        store.connectionState == .ready && store.selectedContext?.id == context.id
    }

    private func isInvalidCurrent(_ context: KubeContext) -> Bool {
        store.connectionState == .invalidContext && store.kubeconfigStatus?.currentContext == context.name
    }

    private func selectInitialContext() {
        let currentContextID = store.kubeconfigStatus?.currentContext.flatMap { name in
            store.contexts.first(where: { $0.name == name })?.id
        }
        selectedContextID = store.selectedContext?.id ?? currentContextID ?? store.contexts.first?.id
        renamedContext = selectedContext?.name ?? ""
        copiedContextNamespace = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func preInspectContexts() async {
        let candidates = Array(store.contexts.prefix(Self.maximumPreInspectedContexts))
        let validIDs = Set(store.contexts.map(\.id))
        inspectionsByContextID = inspectionsByContextID.filter { validIDs.contains($0.key) }
        for context in candidates {
            guard !Task.isCancelled else { return }
            if inspectionsByContextID[context.id] != nil { continue }
            guard case .success(let result) = await store.inspectKubeconfigContextResult(context) else { continue }
            guard !Task.isCancelled else { return }
            inspectionsByContextID[context.id] = result
            if selectedContextID == context.id {
                inspection = result
            }
        }
    }

    private func refreshInspection(for context: KubeContext?) async {
        guard let context else {
            inspection = nil
            isInspecting = false
            return
        }
        isInspecting = true
        defer {
            if selectedContextID == context.id { isInspecting = false }
        }
        let outcome = await store.inspectKubeconfigContextResult(context)
        guard !Task.isCancelled, selectedContextID == context.id else { return }
        switch outcome {
        case .success(let result):
            inspection = result
            inspectionsByContextID[context.id] = result
        case .failure(let error):
            inspection = nil
            inlineError = "Kubeconfig reference inspection failed: \(error.localizedDescription)"
        }
    }

    private func reloadKubeconfig() {
        inlineError = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            await store.reloadKubeconfig()
            inspectionsByContextID.removeAll()
            if selectedContext == nil {
                selectInitialContext()
            }
            await refreshInspection(for: selectedContext)
        }
    }

    private func rename() {
        guard let context = selectedContext else { return }
        let target = trimmedRenamedContext
        inlineError = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            if await store.renameKubeContext(context, to: target) {
                inspectionsByContextID.removeValue(forKey: context.id)
                selectedContextID = target
            } else if let err = store.errorMessage {
                inlineError = err
                store.errorMessage = nil
            }
        }
    }

    private func delete() {
        guard let context = selectedContext else { return }
        inlineError = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            if await store.deleteKubeContext(context) {
                inspectionsByContextID.removeValue(forKey: context.id)
                selectedContextID = store.selectedContext?.id ?? store.contexts.first?.id
            } else if let err = store.errorMessage {
                inlineError = err
                store.errorMessage = nil
            }
        }
    }

    private func copy() {
        guard let context = selectedContext else { return }
        let name = trimmedCopiedContextName
        let namespace = trimmedCopiedNamespace
        inlineError = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            if let copy = await store.copyKubeContext(context, to: name, namespace: namespace) {
                selectedContextID = copy.id
            } else if let err = store.errorMessage {
                inlineError = err
                store.errorMessage = nil
            }
        }
    }
}

/// Concrete row observing `backgroundProminence`, `colorSchemeContrast`, and
/// `colorScheme` so selected context rows stay legible across accent colors.
private struct ContextManagerRow: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    let context: KubeContext
    let state: KubeconfigContextManagerView.ContextReadinessKind
    let isDisposablePolicyBlocked: Bool

    var body: some View {
        let isEmphasized = backgroundProminence == .increased
        let primaryText = isEmphasized ? Color(nsColor: .alternateSelectedControlTextColor) : Color.primary
        let secondaryText = isEmphasized
            ? Color(nsColor: .alternateSelectedControlTextColor).opacity(colorSchemeContrast == .increased ? 1.0 : 0.88)
            : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if state == .active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(isEmphasized ? primaryText : ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme))
                        .accessibilityHidden(true)
                } else if state == .brokenReferences || state == .invalidCurrent {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(isEmphasized ? primaryText : (state == .brokenReferences
                            ? ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme)
                            : ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)))
                        .accessibilityHidden(true)
                } else if state == .disposableBlocked {
                    Image(systemName: "shield.slash.fill")
                        .font(.caption)
                        .foregroundStyle(isEmphasized ? primaryText : ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme))
                        .accessibilityHidden(true)
                } else if state == .ready {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(isEmphasized ? primaryText : ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme).opacity(0.75))
                        .accessibilityHidden(true)
                }

                Text(context.name)
                    .fontWeight(state == .active ? .semibold : .regular)
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
                statusBadge(isEmphasized: isEmphasized, primaryText: primaryText, secondaryText: secondaryText)
            }

            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)")
                .font(.caption)
                .foregroundStyle(secondaryText)
                .lineLimit(1)

            if let ns = context.namespace, !ns.isEmpty {
                Label("Namespace: \(ns)", systemImage: "square.stack.3d.up")
                    .font(.caption2)
                    .foregroundStyle(!isEmphasized && state == .namespaceWarning
                        ? ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)
                        : secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusBadge(isEmphasized: Bool, primaryText: Color, secondaryText: Color) -> some View {
        let label: String? = switch state {
        case .active: "Active"
        case .ready: "Ready"
        case .namespaceWarning: "Namespace"
        case .disposableBlocked: "Blocked"
        case .brokenReferences: "Broken Refs"
        case .invalidCurrent: isDisposablePolicyBlocked ? "Blocked" : "Invalid"
        case .unchecked: nil
        }
        if let label {
            if state == .ready {
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(secondaryText)
            } else if isEmphasized {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(primaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(Capsule().strokeBorder(primaryText.opacity(0.65), lineWidth: 1))
            } else {
                let color: Color = switch state {
                case .active: ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme)
                case .brokenReferences: ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme)
                default: ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)
                }
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(colorSchemeContrast == .increased ? 0.20 : 0.14), in: Capsule())
            }
        }
    }
}

/// A deliberately small relationship graph for one kubeconfig context. The
/// graph visualizes only names and map-key integrity; no kubeconfig value is
/// rendered here, so endpoint and credential fields stay opaque.
private struct KubeconfigReferenceGraph: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    let inspection: KubeconfigContextInspection?
    let isLoading: Bool
    let refresh: () -> Void
    let reloadKubeconfig: () -> Void

    private var secondaryTextColor: Color {
        ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
    }

    var body: some View {
        if isLoading {
            ProgressView("Checking saved references…")
        } else if let inspection, let context = inspection.context {
            VStack(alignment: .leading, spacing: 10) {
                relationship(source: context.name, destination: inspection.cluster, label: "Cluster", symbol: "server.rack")
                relationship(source: context.name, destination: inspection.authInfo, label: "User", symbol: "person.crop.circle")

                if inspection.diagnostics.isEmpty {
                    Label("All saved references resolve.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme))
                        .accessibilityLabel("All saved kubeconfig references resolve")
                } else {
                    ForEach(inspection.diagnostics) { diagnostic in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(SensitiveMetadataRedactor.redactDiagnosticText(diagnostic.message), systemImage: diagnostic.symbolName)
                                .foregroundStyle(diagnostic.severity == "error"
                                    ? ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme)
                                    : ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                            if let hint = recoveryHint(for: diagnostic) {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(secondaryTextColor)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.leading, 22)
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Recheck References", action: refresh)
                        .help("Read kubeconfig relationship names again without displaying credentials or endpoints")
                    if inspection.hasErrors {
                        Button("Reload Kubeconfig", action: reloadKubeconfig)
                            .help("Reload kubeconfig from disk after repairing missing references")
                    }
                }
                Text("Only context, cluster, and user reference names are shown. Servers, certificates, tokens, and authentication settings stay in kubeconfig.")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label("Reference details are unavailable.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(secondaryTextColor)
                HStack(spacing: 8) {
                    Button("Recheck References", action: refresh)
                    Button("Reload Kubeconfig", action: reloadKubeconfig)
                }
            }
        }
    }

    private func recoveryHint(for diagnostic: KubeconfigDiagnostic) -> String? {
        switch diagnostic.code {
        case "cluster_reference_missing":
            return "Add the referenced cluster entry to your kubeconfig file and reload, or switch to a context whose cluster resolves."
        case "cluster_reference_empty":
            return "Assign a valid cluster reference to this context in kubeconfig and reload."
        case "cluster_server_empty":
            return "Configure a valid HTTPS server endpoint on this cluster entry in kubeconfig and reload."
        case "auth_reference_missing":
            return "Add the referenced user credentials entry to kubeconfig and reload, or choose another context."
        case "auth_reference_empty":
            return "No user entry is named; connecting succeeds only if cluster authentication is supplied out of band."
        case "disposable_policy_blocked":
            return "Switch to a disposable loopback HTTPS context (127.0.0.1 or [::1]) without proxies, exec auth, or external credential files."
        case "namespace_invalid":
            return "Duplicate this context with a valid lowercase DNS-1123 namespace, or update the namespace in kubeconfig."
        case "current_context_missing":
            return "Select a valid context from the list to connect for this session."
        default:
            return nil
        }
    }

    @ViewBuilder
    private func relationship(source: String, destination: KubeconfigReference, label: String, symbol: String) -> some View {
        let destName = destination.name.isEmpty ? "No \(label.lowercased()) reference" : destination.name
        HStack(spacing: 8) {
            Label(source, systemImage: "circle")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(source)
            Image(systemName: "arrow.right")
                .foregroundStyle(secondaryTextColor)
                .accessibilityHidden(true)
            Label(destName, systemImage: symbol)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(destName)
            Spacer(minLength: 0)
            Label(destination.exists ? "Resolved" : "Missing", systemImage: destination.exists ? "checkmark.circle" : "xmark.circle")
                .foregroundStyle(destination.exists
                    ? ResourceStatusStyle.statusColor(for: "ready", contrast: colorSchemeContrast, colorScheme: colorScheme)
                    : ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                .labelStyle(.titleAndIcon)
        }
        .accessibilityElement(children: .combine)
        if destination.usedBy.count > 1 {
            Text("Shared by \(destination.usedBy.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(secondaryTextColor)
                .padding(.leading, 24)
        }
    }
}
