import SwiftUI

/// Graphical context management deliberately works at the context-reference
/// layer only. It never reads or writes cluster endpoints, certificate data, or
/// user credentials from kubeconfig.
struct KubeconfigContextManagerView: View {
    private enum ContextReadinessKind: Equatable {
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
    @State private var inspection: KubeconfigContextInspection?
    @State private var inspectionsByContextID: [KubeContext.ID: KubeconfigContextInspection] = [:]
    @State private var isInspecting = false

    private static let maximumPreInspectedContexts = 30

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
        return "\(source)|\(path)|\(store.connectionState)|\(names)"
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
        let current = copiedContextNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty {
            names.insert(current)
        }
        return names.sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Kubeconfig Contexts").font(.headline)
                    Text("Inspect readiness, switch contexts, or manage saved references without exposing credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                Button("Close") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            if let selectionError = store.contextSelectionError, !selectionError.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(selectionError)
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
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(diagnostic.title)
                            .font(.caption.weight(.semibold))
                        if !guidance.isEmpty, guidance.caseInsensitiveCompare(diagnostic.title) != .orderedSame {
                            Text(guidance)
                                .font(.caption)
                                .foregroundStyle(.secondary)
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
        .onAppear { selectInitialContext() }
        .onChange(of: selectedContextID) { _, _ in
            renamedContext = selectedContext?.name ?? ""
            copiedContextName = ""
            copiedContextNamespace = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            inspection = selectedContext.flatMap { inspectionsByContextID[$0.id] }
        }
        .task(id: selectedContextID) {
            await refreshInspection(for: selectedContext)
        }
        .task(id: contextListFingerprint) {
            await preInspectContexts()
        }
        .confirmationDialog("Rename kubeconfig context?", isPresented: $confirmRename, titleVisibility: .visible) {
            Button("Rename") { rename() }
        } message: {
            Text("K9k will rename only the context reference in kubeconfig. Cluster endpoints and credentials are unchanged.")
        }
        .confirmationDialog("Duplicate kubeconfig context?", isPresented: $confirmCopy, titleVisibility: .visible) {
            Button("Duplicate Context") { copy() }
        } message: {
            Text("K9k will create \(copiedContextName.trimmingCharacters(in: .whitespacesAndNewlines)) using \(selectedContext?.name ?? "the selected context")'s saved cluster and user references. Credentials and endpoint settings are unchanged.")
        }
        .confirmationDialog("Delete kubeconfig context?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Context", role: .destructive) { delete() }
        } message: {
            Text("K9k will remove this inactive context reference from kubeconfig. It will not remove its cluster or user credentials.")
        }
    }

    private var contextListColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Filter contexts, cluster, user, namespace…", text: $searchText)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("contextManager.searchField")
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear context filter")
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
                        .foregroundStyle(.secondary)
                    Spacer()
                    if attentionContextCount > 0 {
                        Label("\(attentionContextCount) need attention", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(10)
            Divider()

            if filteredContexts.isEmpty && !store.contexts.isEmpty {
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
                    contextRow(for: context)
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
    private func contextRow(for context: KubeContext) -> some View {
        let state = readiness(for: context)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if state == .active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                } else if state == .brokenReferences || state == .invalidCurrent {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(state == .brokenReferences ? Color.red : Color.orange)
                        .accessibilityHidden(true)
                } else if state == .disposableBlocked {
                    Image(systemName: "shield.slash.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                } else if state == .ready {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(.green.opacity(0.7))
                        .accessibilityHidden(true)
                }

                Text(context.name)
                    .fontWeight(state == .active ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
                statusBadge(for: state)
            }

            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let ns = context.namespace, !ns.isEmpty {
                Label("Namespace: \(ns)", systemImage: "square.stack.3d.up")
                    .font(.caption2)
                    .foregroundStyle(state == .namespaceWarning ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusBadge(for state: ContextReadinessKind) -> some View {
        switch state {
        case .active:
            Text("Active")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.14), in: Capsule())
        case .ready:
            Text("Ready")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        case .namespaceWarning:
            Text("Namespace")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.14), in: Capsule())
        case .disposableBlocked:
            Text("Blocked")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.14), in: Capsule())
        case .brokenReferences:
            Text("Broken Refs")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.14), in: Capsule())
        case .invalidCurrent:
            Text(isDisposablePolicyBlocked ? "Blocked" : "Invalid")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.14), in: Capsule())
        case .unchecked:
            EmptyView()
        }
    }

    @ViewBuilder
    private func contextDetailForm(for context: KubeContext) -> some View {
        let state = readiness(for: context)
        let isBlockedOrBroken = state == .brokenReferences || state == .disposableBlocked || state == .invalidCurrent
        Form {
            Section("Context") {
                contextReadinessCallout(for: context, state: state, inspection: selectedInspection)
                LabeledContent("Cluster", value: context.cluster.isEmpty ? "None" : context.cluster)
                LabeledContent("User", value: context.user.isEmpty ? "None" : context.user)
                LabeledContent("Default namespace", value: context.namespace?.isEmpty == false ? context.namespace! : "Kubernetes default")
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
                            .foregroundStyle(state == .brokenReferences ? Color.red : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if store.isReadOnly {
                        Text("Switching contexts remains available in Read-only Mode.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                Button("Rename…") { confirmRename = true }
                    .disabled(isWorking || renamedContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || renamedContext == context.name || store.isReadOnly)
            }
            Section("Duplicate") {
                TextField("New context name", text: $copiedContextName)
                Picker("Default namespace", selection: $copiedContextNamespace) {
                    Text("Kubernetes default").tag("")
                    ForEach(duplicateNamespaceChoices, id: \.self) { Text($0).tag($0) }
                }
                Button("Duplicate Context…") { confirmCopy = true }
                    .disabled(isWorking || copiedContextName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || copiedContextName.trimmingCharacters(in: .whitespacesAndNewlines) == context.name || store.contexts.contains(where: { $0.name == copiedContextName.trimmingCharacters(in: .whitespacesAndNewlines) }) || store.isReadOnly)
                Text("The new context keeps this context's cluster and user references. Credentials and endpoint settings are not displayed or changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Remove") {
                Button("Delete Inactive Context…", role: .destructive) { confirmDelete = true }
                    .disabled(isWorking || context.active || store.isReadOnly)
                if context.active {
                    Text("Select another context before this one can be removed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
        Task {
            isWorking = true
            defer { isWorking = false }
            await store.selectContext(context)
            if store.connectionState == .ready, store.selectedContext?.id == context.id {
                isPresented = false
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
                    .foregroundStyle(.green)
                if store.namespaceDiagnostic?.category == .forbidden {
                    Text("Namespace-scoped context: cluster-wide namespace listing is denied; browsing is scoped to “\(store.selectedNamespace)”. Use the Namespace menu to enter another permitted namespace.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let ns = context.namespace, !ns.isEmpty {
                    Text("Default namespace “\(ns)” is configured in kubeconfig. Active session scope is “\(store.selectedNamespace)”.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Connected to this context. Narrow scope to a single namespace from the Namespace menu when using least-privilege roles.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .ready:
                Label("Ready to Connect", systemImage: "checkmark.circle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.green)
                if let ns = context.namespace, !ns.isEmpty {
                    Text("All saved references resolve. Connecting opens directly in namespace “\(ns)” (suited for least-privilege namespace-scoped roles).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("All saved references resolve. No default namespace is set, so K9k starts in All Namespaces until you pick or enter a namespace.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .namespaceWarning:
                Label("Ready with Default Namespace Warning", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Cluster and user references resolve, but default namespace “\(context.namespace ?? "")” is not a valid DNS-1123 label. Duplicate this context with a valid namespace or enter one after connecting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .disposableBlocked:
                Label("Blocked by Disposable-Only Policy", systemImage: "shield.slash.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                let blockedMessage = inspection?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })?.message
                    ?? store.kubeconfigStatus?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })?.message
                    ?? "Disposable-only mode permits only explicit loopback HTTPS endpoints (127.0.0.1 or ::1) without proxies, exec auth, or external credential files."
                Text(blockedMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .brokenReferences, .invalidCurrent:
                Label("Broken Kubeconfig References", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.red)
                let issues = inspection?.diagnostics.filter { $0.severity == "error" }.map(\.message) ?? []
                if !issues.isEmpty {
                    Text(issues.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("One or more cluster or user references for “\(context.name)” are missing or invalid in kubeconfig.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .unchecked:
                Label("Saved Kubeconfig Context", systemImage: "server.rack")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                if let ns = context.namespace, !ns.isEmpty {
                    Text("Default namespace: “\(ns)”. Checking saved cluster and user references…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
            guard let result = await store.inspectKubeconfigContext(context) else { return }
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
        let result = await store.inspectKubeconfigContext(context)
        guard !Task.isCancelled, selectedContextID == context.id else { return }
        inspection = result
        if let result {
            inspectionsByContextID[context.id] = result
        }
    }

    private func reloadKubeconfig() {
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
        isWorking = true
        Task {
            defer { isWorking = false }
            if await store.renameKubeContext(context, to: renamedContext) {
                let target = renamedContext.trimmingCharacters(in: .whitespacesAndNewlines)
                inspectionsByContextID.removeValue(forKey: context.id)
                selectedContextID = target
            }
        }
    }

    private func delete() {
        guard let context = selectedContext else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            if await store.deleteKubeContext(context) {
                inspectionsByContextID.removeValue(forKey: context.id)
                selectedContextID = store.selectedContext?.id ?? store.contexts.first?.id
            }
        }
    }

    private func copy() {
        guard let context = selectedContext else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            if let copy = await store.copyKubeContext(context, to: copiedContextName, namespace: copiedContextNamespace) {
                selectedContextID = copy.id
            }
        }
    }
}

/// A deliberately small relationship graph for one kubeconfig context. The
/// graph visualizes only names and map-key integrity; no kubeconfig value is
/// rendered here, so endpoint and credential fields stay opaque.
private struct KubeconfigReferenceGraph: View {
    let inspection: KubeconfigContextInspection?
    let isLoading: Bool
    let refresh: () -> Void
    let reloadKubeconfig: () -> Void

    var body: some View {
        if isLoading {
            ProgressView("Checking saved references…")
        } else if let inspection, let context = inspection.context {
            VStack(alignment: .leading, spacing: 10) {
                relationship(source: context.name, destination: inspection.cluster, label: "Cluster", symbol: "server.rack")
                relationship(source: context.name, destination: inspection.authInfo, label: "User", symbol: "person.crop.circle")

                if inspection.diagnostics.isEmpty {
                    Label("All saved references resolve.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("All saved kubeconfig references resolve")
                } else {
                    ForEach(inspection.diagnostics) { diagnostic in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(diagnostic.message, systemImage: diagnostic.symbolName)
                                .foregroundStyle(diagnostic.severity == "error" ? Color.red : Color.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            if let hint = recoveryHint(for: diagnostic) {
                                Text(hint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label("Reference details are unavailable.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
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
        HStack(spacing: 8) {
            Label(source, systemImage: "circle")
                .lineLimit(1)
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Label(destination.name.isEmpty ? "No \(label.lowercased()) reference" : destination.name, systemImage: symbol)
                .lineLimit(1)
            Spacer(minLength: 0)
            Label(destination.exists ? "Resolved" : "Missing", systemImage: destination.exists ? "checkmark.circle" : "xmark.circle")
                .foregroundStyle(destination.exists ? .green : .red)
                .labelStyle(.titleAndIcon)
        }
        .accessibilityElement(children: .combine)
        if destination.usedBy.count > 1 {
            Text("Shared by \(destination.usedBy.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 24)
        }
    }
}
