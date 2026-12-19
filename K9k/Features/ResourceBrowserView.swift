import AppKit
import SwiftUI

struct ResourceBrowserView: View {
    @Environment(ClusterStore.self) private var store
    @Binding var inspectorIsPresented: Bool
    @Binding var destructiveConfirmation: Bool
    let availableColumnWidth: CGFloat
    var focusFilterNonce: Int = 0
    var openCustomNamespace: () -> Void = {}
    var openContextManager: () -> Void = {}
    @State private var sortOrder = [KeyPathComparator(\ResourceSummary.name)]
    @FocusState private var filterFieldFocused: Bool

    var body: some View {
        @Bindable var store = store
        Group {
            if store.connectionState != .ready {
                OnboardingRecoveryView(openContextManager: openContextManager)
            } else if let type = store.selectedResourceType {
                let title = browserTitle(for: type)
                let trimmedSearch = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if let diagnostic = store.resourceListDiagnostic, store.resources.isEmpty {
                    PermissionRecoveryEmptyView(
                        diagnostic: diagnostic,
                        onSwitchToNamespace: { namespace in
                            _ = store.addCustomNamespace(namespace)
                        },
                        onEnterCustomNamespace: (diagnostic.category == .forbidden && type.namespaced) ? openCustomNamespace : nil,
                        onSwitchContext: store.contexts.count > 1 ? openContextManager : nil,
                        onChooseKubeconfig: {
                            if let path = KubeconfigFilePicker.chooseFile() {
                                Task { await store.reloadKubeconfig(path: path) }
                            }
                        },
                        onCheckAccess: { store.openAccessCheck(prefill: $0) },
                        onRetry: {
                            Task {
                                if diagnostic.category == .unauthorized {
                                    await store.reloadKubeconfig()
                                } else {
                                    await store.loadResources()
                                }
                            }
                        }
                    )
                    .navigationTitle(title)
                } else if store.resources.isEmpty && store.isLoading {
                    ProgressView("Loading \(SidebarView.sidebarTitle(for: type))…")
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Loading \(SidebarView.sidebarTitle(for: type))")
                        .navigationTitle(title)
                } else if store.resources.isEmpty {
                    emptyResourceListView(for: type)
                        .navigationTitle(title)
                } else if store.visibleResources.isEmpty && !trimmedSearch.isEmpty {
                    ContentUnavailableView {
                        Label("No Matching \(SidebarView.sidebarTitle(for: type))", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text("No loaded \(type.kind) matches “\(trimmedSearch)”.")
                    } actions: {
                        Button("Clear Filter") { store.searchText = "" }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(title)
                } else {
                    let customColumns = store.customColumns(for: type)
                    let configuredColumns = customColumns.isEmpty ? K9sViewColumn.nativeColumns(for: type) : customColumns
                    let columns = columnsThatFit(configuredColumns, availableWidth: availableColumnWidth)
                    Table(store.visibleResources, selection: $store.selectedResources, sortOrder: $sortOrder) {
                        // Native resource layouts and K9s custom views share the
                        // same Table rendering path. No concatenated pseudo-cell
                        // or unsupported empty renderer columns are introduced.
                        TableColumnForEach(columns) { column in
                            TableColumn(column.title) { resource in
                                browserCell(column, resource: resource, showsNamespaceSubtitle: customColumns.isEmpty)
                            }
                            .width(
                                min: columnMinimumWidth(column),
                                ideal: columnIdealWidth(column),
                                max: columnMaximumWidth(column)
                            )
                        }
                    }
                    .tableStyle(.inset)
                    .alternatingRowBackgrounds(.disabled)
                    .scrollContentBackground(.hidden)
                    // Keep operational row text and selection fills inside the
                    // system-negotiated detail column. The split view already
                    // accounts for its sidebar; adding a second inset crushes the
                    // browser at compact widths.
                    .clipped()
                    .onChange(of: sortOrder) { _, newOrder in store.sortResources(using: newOrder) }
                    .contextMenu(forSelectionType: ResourceSummary.ID.self) { selection in
                        Button("Copy Name") { store.copySelectedName() }
                        Divider()
                        Button("Delete…", role: .destructive) { destructiveConfirmation = true }
                            .disabled(!store.canDeleteSelected || selection.isEmpty)
                    } primaryAction: { _ in inspectorIsPresented = true }
                    .navigationTitle(title)
                }
            } else {
                ContentUnavailableView("No Resource Selected", systemImage: "cube.transparent", description: Text("Choose a Kubernetes resource from the resource catalog."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.connectionState == .ready {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("Filter resource name, kind, or namespace", text: Bindable(store).searchText)
                            .textFieldStyle(.roundedBorder)
                            .focused($filterFieldFocused)
                            .help("Filter loaded resources by name, kind, or namespace (⌘F). Press Esc to clear or exit.")
                            .accessibilityLabel("Filter resources")
                            .accessibilityIdentifier("browser.filterField")
                            .onKeyPress(.escape) {
                                if !store.searchText.isEmpty {
                                    store.searchText = ""
                                } else {
                                    filterFieldFocused = false
                                }
                                return .handled
                            }
                        if !store.searchText.isEmpty {
                            Button {
                                store.searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear filter (Esc)")
                            .accessibilityLabel("Clear filter")
                        }
                        if store.isLoading && !store.resources.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                                .help("Refreshing resources")
                                .accessibilityLabel("Refreshing resources")
                        }
                        if !store.resources.isEmpty {
                            Text(resourceCountLabel)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .accessibilityLabel(resourceCountAccessibilityLabel)
                        }
                        Menu("Export") {
                            Button("Copy Visible Rows as TSV") { copyVisibleRows() }
                            Divider()
                            Button("Save Visible Rows as JSON…") { saveVisibleRows(as: .json) }
                            Button("Save Visible Rows as CSV…") { saveVisibleRows(as: .csv) }
                            Button("Save Visible Rows as TSV…") { saveVisibleRows(as: .tsv) }
                            Divider()
                            Button("Save Current Window as PNG…") { saveCurrentWindowScreenshot() }
                        }
                        .menuStyle(.borderedButton)
                        .fixedSize()
                        .help("Copy or save visible resource rows")
                        if !store.labelSelector.isEmpty || !store.fieldSelector.isEmpty {
                            Menu {
                                if !store.labelSelector.isEmpty { Text("Label: \(store.labelSelector)") }
                                if !store.fieldSelector.isEmpty { Text("Field: \(store.fieldSelector)") }
                                Divider()
                                Button("Clear Selectors") {
                                    store.clearSelectors()
                                    Task { await store.loadResources() }
                                }
                            } label: {
                                Label("Selectors", systemImage: "line.3.horizontal.decrease")
                            }
                            .menuStyle(.borderedButton)
                            .fixedSize()
                            .help("Active Kubernetes label or field selectors (⇧⌘F)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(WindowBackgroundShapeStyle.windowBackground)

                    if store.namespaceDiagnostic == nil && store.watchDiagnostic == nil {
                        Divider()
                    }

                    if let nsDiagnostic = store.namespaceDiagnostic {
                        InlineRecoveryBanner(
                            diagnostic: nsDiagnostic,
                            secondaryActionTitle: "Enter Namespace…",
                            onSecondaryAction: openCustomNamespace,
                            onCheckAccess: { store.openAccessCheck(prefill: $0) },
                            onRetry: {
                                Task {
                                    if nsDiagnostic.category == .unauthorized {
                                        await store.reloadKubeconfig()
                                    } else {
                                        await store.loadNamespaces()
                                    }
                                }
                            }
                        )
                    }
                    if let watchDiagnostic = store.watchDiagnostic {
                        InlineRecoveryBanner(
                            diagnostic: watchDiagnostic,
                            onCheckAccess: { store.openAccessCheck(prefill: $0) },
                            onRetry: {
                                Task {
                                    if watchDiagnostic.category == .unauthorized {
                                        await store.reloadKubeconfig()
                                    } else {
                                        await store.loadResources()
                                    }
                                }
                            }
                        )
                    }
                }
            }
        }
        .background(WindowBackgroundShapeStyle.windowBackground)
        .onChange(of: focusFilterNonce) { _, _ in
            guard store.connectionState == .ready else { return }
            filterFieldFocused = true
        }
    }

    private func browserTitle(for type: ResourceType) -> String {
        store.labelSelector == "owner=helm" && type.resource == "secrets" ? "Helm Releases" : type.kind
    }

    private var resourceCountLabel: String {
        let total = store.resources.count
        let visible = store.visibleResources.count
        if !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(visible) of \(total)"
        }
        return "\(total) \(total == 1 ? "item" : "items")"
    }

    private var resourceCountAccessibilityLabel: String {
        let total = store.resources.count
        let visible = store.visibleResources.count
        if !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Showing \(visible) of \(total) loaded resources"
        }
        return "\(total) \(total == 1 ? "resource" : "resources") loaded"
    }

    @ViewBuilder
    private func emptyResourceListView(for type: ResourceType) -> some View {
        let hasSelectors = !store.labelSelector.isEmpty || !store.fieldSelector.isEmpty
        let isScopedNamespace = type.namespaced && store.selectedNamespace != NamespaceSelection.all
        let descriptionText: String = if hasSelectors {
            "No \(type.kind) resources match the active label or field selectors."
        } else if isScopedNamespace {
            "There are no \(type.kind) resources in namespace “\(store.selectedNamespace)”."
        } else {
            "There are no \(type.kind) resources in this cluster."
        }

        ContentUnavailableView {
            Label("No \(SidebarView.sidebarTitle(for: type))", systemImage: SidebarView.symbolName(for: type))
        } description: {
            Text(descriptionText)
        } actions: {
            if hasSelectors {
                Button("Clear Selectors") {
                    store.clearSelectors()
                    Task { await store.loadResources() }
                }
                .buttonStyle(.borderedProminent)
            } else if isScopedNamespace,
                      store.namespaces.contains(NamespaceSelection.all),
                      store.namespaceDiagnostic == nil {
                Button("Show All Namespaces") {
                    store.selectedNamespace = NamespaceSelection.all
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available": .green
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted": .red
        case "pending", "terminating", "progressing", "containercreating", "podinitializing": .orange
        default: .secondary
        }
    }

    private func statusSymbol(_ status: String) -> String? {
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available": "checkmark.circle.fill"
        case "succeeded", "completed": "checkmark.circle"
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted": "xmark.circle.fill"
        case "pending", "terminating", "progressing", "containercreating", "podinitializing": "clock.fill"
        default: nil
        }
    }

    private func statusForegroundStyle(for status: String, isSelected: Bool) -> AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(HierarchicalShapeStyle.primary)
        }
        return AnyShapeStyle(statusColor(status))
    }

    private func truncationMode(for source: K9sViewColumn.Source) -> Text.TruncationMode {
        switch source {
        case .name, .namespace, .uid, .projection, .labels:
            .middle
        default:
            .tail
        }
    }

    /// `TableColumn` uses a deeply generic builder. Type-erasing this small
    /// runtime-configured cell keeps custom K9s view columns scalable without
    /// making Swift's type checker re-solve every source-kind combination.
    private func browserCell(_ column: K9sViewColumn, resource: ResourceSummary, showsNamespaceSubtitle: Bool) -> AnyView {
        if case .name = column.source {
            return AnyView(VStack(alignment: .leading, spacing: 2) {
                Text(resource.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(resource.name)
                if showsNamespaceSubtitle, let namespace = resource.namespace, !namespace.isEmpty {
                    Text(namespace)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(namespace)
                }
            })
        } else if case .status = column.source {
            let value = column.value(for: resource)
            let isSelected = store.selectedResources.contains(resource.id)
            let style = statusForegroundStyle(for: resource.status, isSelected: isSelected)
            return AnyView(HStack(spacing: 5) {
                if let symbol = statusSymbol(resource.status) {
                    Image(systemName: symbol)
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
                Text(value)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(style)
            .frame(maxWidth: .infinity, alignment: column.rightAligned ? .trailing : .leading)
            .help(value))
        } else {
            let value = column.value(for: resource)
            return AnyView(Text(value)
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(truncationMode(for: column.source))
                .multilineTextAlignment(column.rightAligned ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: column.rightAligned ? .trailing : .leading)
                .help(value))
        }
    }

    private func columnMinimumWidth(_ column: K9sViewColumn) -> CGFloat {
        switch column.source {
        case .name: WorkspaceGeometry.tableNameMinimumWidth
        case .status: WorkspaceGeometry.tableStatusMinimumWidth
        case .age: WorkspaceGeometry.tableAgeMinimumWidth
        case .labels: WorkspaceGeometry.tableLabelsMinimumWidth
        default: column.title.count > 14 ? WorkspaceGeometry.tableWideMinimumWidth : WorkspaceGeometry.tableStandardMinimumWidth
        }
    }

    private func columnIdealWidth(_ column: K9sViewColumn) -> CGFloat {
        switch column.source {
        case .name: WorkspaceGeometry.tableNameIdealWidth
        case .status: WorkspaceGeometry.tableStatusIdealWidth
        case .age: WorkspaceGeometry.tableAgeIdealWidth
        case .labels: WorkspaceGeometry.tableLabelsIdealWidth
        default: column.title.count > 14 ? WorkspaceGeometry.tableWideIdealWidth : WorkspaceGeometry.tableStandardIdealWidth
        }
    }

    private func columnMaximumWidth(_ column: K9sViewColumn) -> CGFloat? {
        switch column.source {
        case .age: WorkspaceGeometry.tableAgeMaximumWidth
        default: nil
        }
    }

    /// K9s drops low-priority columns as the terminal narrows. Do the native
    /// equivalent so SwiftUI never needs to horizontally scroll the Name
    /// column beneath the sidebar. Name, Status, and Age are considered first;
    /// remaining configured columns fill the measured browser budget in their
    /// original order.
    private func columnsThatFit(_ columns: [K9sViewColumn], availableWidth: CGFloat) -> [K9sViewColumn] {
        guard columns.count > 1, availableWidth > 0 else { return columns }
        let fullWidth = WorkspaceGeometry.estimatedTableWidth(
            minimumColumnWidths: columns.map(columnMinimumWidth)
        )
        guard fullWidth > availableWidth else { return columns }

        var chosen = Set<Int>()
        let nameIndex = columns.firstIndex { if case .name = $0.source { true } else { false } } ?? columns.startIndex
        let priorityIndices = [
            nameIndex,
            columns.firstIndex { if case .status = $0.source { true } else { false } },
            columns.firstIndex { if case .age = $0.source { true } else { false } },
        ].compactMap { $0 }

        func addingFits(_ index: Int) -> Bool {
            let candidate = (chosen.union([index])).sorted().map { columnMinimumWidth(columns[$0]) }
            return WorkspaceGeometry.estimatedTableWidth(minimumColumnWidths: candidate) <= availableWidth
        }

        for index in priorityIndices where !chosen.contains(index) {
            if chosen.isEmpty || addingFits(index) { chosen.insert(index) }
        }
        for index in columns.indices where !chosen.contains(index) {
            if addingFits(index) { chosen.insert(index) }
        }
        return columns.indices.compactMap { chosen.contains($0) ? columns[$0] : nil }
    }

    private enum ExportFormat: String { case json, csv, tsv }

    private func copyVisibleRows() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tabularRows(separator: "\t"), forType: .string)
    }

    private func saveVisibleRows(as format: ExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "k9k-\(store.selectedResourceType?.resource ?? "resources").\(format.rawValue)"
        panel.allowedContentTypes = switch format {
        case .json: [.json]
        case .csv: [.commaSeparatedText]
        case .tsv: [.tabSeparatedText]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let contents: String
        switch format {
        case .json:
            contents = prettyJSONRows()
        case .csv:
            contents = tabularRows(separator: ",")
        case .tsv:
            contents = tabularRows(separator: "\t")
        }
        do {
            try contents.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            store.errorMessage = "K9k could not save the resource export: \(error.localizedDescription)"
        }
    }

    private func saveCurrentWindowScreenshot() {
        let resource = store.selectedResourceType?.resource ?? "resources"
        Task {
            do {
                try await WindowScreenshotExporter.saveCurrentWindow(named: "k9k-\(resource)-window.png")
            } catch {
                store.errorMessage = "K9k could not save the window screenshot: \(error.localizedDescription)"
            }
        }
    }

    private func tabularRows(separator: String) -> String {
        let headers = ["Name", "Namespace", "Kind", "Status", "Age"]
        let rows = store.visibleResources.map { [$0.name, $0.namespace ?? "", $0.kind, $0.status, $0.age] }
        return ([headers] + rows).map { $0.map { escaped($0, separator: separator) }.joined(separator: separator) }.joined(separator: "\n") + "\n"
    }

    private func escaped(_ value: String, separator: String) -> String {
        guard separator == "," else { return value.replacing("\t", with: " ").replacing("\n", with: " ") }
        guard value.contains(",") || value.contains("\"") || value.contains("\n") else { return value }
        return "\"\(value.replacing("\"", with: "\"\""))\""
    }

    private func prettyJSONRows() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(store.visibleResources) else { return "[]\n" }
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}
