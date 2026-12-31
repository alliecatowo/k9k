import Foundation
import SwiftUI

private struct DeleteConfirmationTarget: Equatable {
    let ids: Set<ResourceSummary.ID>
    let kind: String
    let summary: String
    let contextName: String
}

private struct SingleResourceConfirmationTarget: Equatable {
    let resource: ResourceSummary
    let kind: String
    let contextName: String
}

private enum ResourceSheet: Identifiable {
    case logs(ResourceSummary)
    case portForward(ResourceSummary)
    case terminal(ResourceSummary, PodTerminalMode)
    case podFileTransfer(ResourceSummary)
    case imageScan(ResourceSummary)
    case manifestEditor(ResourceSummary, ResourceType)
    case relationships(ResourceSummary, ResourceType)
    case scale(ResourceSummary, ResourceType)
    case nodeDrain(ResourceSummary)
    case nodeShell(ResourceSummary)
    case debug(ResourceSummary)
    case plugin(K9sPlugin, ResourceSummary, ResourceType)

    var id: String {
        switch self {
        case .logs(let r): "logs|\(r.id)"
        case .portForward(let r): "pf|\(r.id)"
        case .terminal(let r, let mode): "term|\(mode)|\(r.id)"
        case .podFileTransfer(let r): "ft|\(r.id)"
        case .imageScan(let r): "scan|\(r.id)"
        case .manifestEditor(let r, let t): "manifest|\(t.id)|\(r.id)"
        case .relationships(let r, let t): "rel|\(t.id)|\(r.id)"
        case .scale(let r, let t): "scale|\(t.id)|\(r.id)"
        case .nodeDrain(let r): "drain|\(r.id)"
        case .nodeShell(let r): "nodeshell|\(r.id)"
        case .debug(let r): "debug|\(r.id)"
        case .plugin(let p, let r, let t): "plugin|\(p.id)|\(t.id)|\(r.id)"
        }
    }
}

struct K9kRootView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var windowID = UUID()
    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @State private var inspectorIsPresented = true
    @State private var inspectorSection: InspectorSection = .overview
    @State private var inspectorRevealGeneration = 0
    @State private var workspaceWidth = WorkspaceGeometry.defaultWindowWidth
    @State private var renderedSidebarWidth = WorkspaceGeometry.sidebarMinimumWidth
    @State private var renderedInspectorWidth = WorkspaceGeometry.inspectorMinimumWidth
    @State private var compactLayoutIsActive = false
    @State private var paletteIsPresented = false
    @State private var deleteTarget: DeleteConfirmationTarget?
    @State private var restartTarget: SingleResourceConfirmationTarget?
    @State private var rollbackConfirmation = false
    @State private var cronJobTarget: SingleResourceConfirmationTarget?
    @State private var cordonTarget: SingleResourceConfirmationTarget?
    @State private var uncordonTarget: SingleResourceConfirmationTarget?
    @State private var activeResourceSheet: ResourceSheet?
    @State private var portForwardListPresented = false
    @State private var benchmarkHistory = BenchmarkHistoryStore()
    @State private var resourceSelectorsPresented = false
    @State private var manifestImportPresented = false
    @State private var pulsePresented = false
    @State private var accessCheckPresented = false
    @State private var effectiveRBACPresented = false
    @State private var navigationHelpPresented = false
    @State private var hostSSHPresented = false
    @State private var customNamespacePresented = false
    @State private var contextManagerPresented = false

    private var isPrimaryStoreWindow: Bool {
        store.primaryWindowID == nil || store.primaryWindowID == windowID
    }

    var body: some View {
        @Bindable var store = store
        let selectionHydration = SelectionHydration(
            contextID: store.selectedContext?.id,
            resourceTypeID: store.selectedResourceType?.id,
            selectedResourceIDs: store.selectedResources
        )
        navigationContent(selectedResourceType: $store.selectedResourceType)
        .toolbar { toolbar }
        .onAppear {
            if store.primaryWindowID == nil {
                store.primaryWindowID = windowID
            }
        }
        .onDisappear {
            if store.primaryWindowID == windowID {
                store.primaryWindowID = nil
            }
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            workspaceWidth = width
            let compact = WorkspaceGeometry.usesCompactSideColumns(windowWidth: width)
            guard compact != compactLayoutIsActive else { return }
            compactLayoutIsActive = compact

            if compact, inspectorIsPresented {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    inspectorIsPresented = false
                }
            }
        }
        .task { await store.connectIfNeeded() }
        .onChange(of: store.contextSessionGeneration) { _, _ in
            dismissContextScopedPresentations()
        }
        .onChange(of: store.discoveredResources) { _, _ in
            guard isPrimaryStoreWindow, !store.isTransitioningWorkspace else { return }
            store.ensureDefaultResourceSelection()
        }
        .onChange(of: store.selectedResourceType) { _, newValue in
            guard isPrimaryStoreWindow, newValue != nil, !store.isTransitioningWorkspace, store.connectionState == .ready else { return }
            Task { await store.loadResources() }
        }
        .onChange(of: store.selectedNamespace) { _, _ in
            guard isPrimaryStoreWindow,
                  !store.isTransitioningWorkspace,
                  store.connectionState == .ready,
                  store.selectedResourceType?.namespaced == true else { return }
            Task { await store.loadResources() }
        }
        .onChange(of: commandRouter.dispatchCount) { _, _ in
            while let command = commandRouter.consume() {
                handleWorkspaceCommand(command)
            }
        }
        .task(id: selectionHydration) {
            guard isPrimaryStoreWindow,
                  !Task.isCancelled,
                  selectionHydration == currentSelectionHydration else { return }
            await store.loadSelectedResourceSummary(for: selectionHydration.selectedResourceIDs.first)
        }
        .onChange(of: store.pulseDrilldownTarget) { _, target in
            if target != nil { pulsePresented = true }
        }
        .onChange(of: store.accessCheckPrefill) { _, prefill in
            if prefill != nil { accessCheckPresented = true }
        }
        .modifier(rootPresentations)
        .sheet(isPresented: $effectiveRBACPresented) {
            EffectiveRBACView(initialResource: store.singleSelectedResource)
        }
        .sheet(isPresented: $customNamespacePresented) {
            CustomNamespaceSheet(isPresented: $customNamespacePresented)
        }
        .sheet(isPresented: $contextManagerPresented) {
            KubeconfigContextManagerView(isPresented: $contextManagerPresented)
        }
    }

    private var currentSelectionHydration: SelectionHydration {
        SelectionHydration(
            contextID: store.selectedContext?.id,
            resourceTypeID: store.selectedResourceType?.id,
            selectedResourceIDs: store.selectedResources
        )
    }

    private func performVisibilityUpdate(_ updates: () -> Void) {
        if accessibilityReduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, updates)
        } else {
            updates()
        }
    }

    private func dismissContextScopedPresentations() {
        performVisibilityUpdate {
            deleteTarget = nil
            restartTarget = nil
            rollbackConfirmation = false
            cronJobTarget = nil
            cordonTarget = nil
            uncordonTarget = nil
            activeResourceSheet = nil
            paletteIsPresented = false
            portForwardListPresented = false
            resourceSelectorsPresented = false
            manifestImportPresented = false
            pulsePresented = false
            accessCheckPresented = false
            effectiveRBACPresented = false
            customNamespacePresented = false
        }
    }

    private func requestDelete(for ids: Set<ResourceSummary.ID>) {
        guard !store.isReadOnly, !ids.isEmpty else { return }
        let matched = store.resources.filter { ids.contains($0.id) }
        guard !matched.isEmpty else { return }
        let kind = matched.first?.kind ?? store.selectedResourceType?.kind ?? "resource"
        let summary: String
        if matched.count == 1, let single = matched.first {
            let scope = single.namespace.map { "\($0)/" } ?? ""
            summary = "\(single.kind) \(scope)\(single.name)"
        } else {
            summary = "\(matched.count) \(kind) resources"
        }
        performVisibilityUpdate {
            deleteTarget = DeleteConfirmationTarget(
                ids: Set(matched.map(\.id)),
                kind: kind,
                summary: summary,
                contextName: store.selectedContext?.name ?? "the active context"
            )
        }
    }

    private func refreshWorkspace() {
        guard !store.isLoading && !store.isSelectingContext else { return }
        if store.connectionState == .ready {
            Task {
                await store.loadNamespaces()
                if store.selectedResourceType == nil {
                    store.ensureDefaultResourceSelection()
                }
                if store.selectedResourceType != nil {
                    await store.loadResources()
                }
            }
        } else {
            Task { await store.reloadKubeconfig() }
        }
    }

    private func handleWorkspaceCommand(_ command: WorkspaceCommandRouter.Command) {
        switch command {
        case .openCommandPalette:
            performVisibilityUpdate { paletteIsPresented = true }
        case .openSelectors:
            guard store.connectionState == .ready else { return }
            performVisibilityUpdate { resourceSelectorsPresented = true }
        case .toggleInspector:
            inspectorPresentation.wrappedValue.toggle()
        case let .selectInspectorSection(section):
            guard store.connectionState == .ready else { return }
            performVisibilityUpdate { inspectorSection = section }
            if !inspectorIsPresented {
                inspectorPresentation.wrappedValue = true
            }
        case .openLogs:
            guard let pod = store.selectedPodResource else { return }
            performVisibilityUpdate { activeResourceSheet = .logs(pod) }
        case .openCustomNamespace:
            guard store.connectionState == .ready else { return }
            performVisibilityUpdate { customNamespacePresented = true }
        case .openContextManager:
            guard !store.contexts.isEmpty else { return }
            performVisibilityUpdate { contextManagerPresented = true }
        case .openAccessCheck:
            guard store.connectionState == .ready else { return }
            performVisibilityUpdate { accessCheckPresented = true }
        case .openNavigationHelp:
            performVisibilityUpdate { navigationHelpPresented = true }
        case .chooseKubeconfig:
            guard !store.isLoading && !store.isSelectingContext else { return }
            if let path = KubeconfigFilePicker.chooseFile() {
                Task { await store.reloadKubeconfig(path: path) }
            }
        case .refresh:
            refreshWorkspace()
        }
    }

    private struct SelectionHydration: Equatable {
        let contextID: String?
        let resourceTypeID: String?
        let selectedResourceIDs: Set<ResourceSummary.ID>
    }

    private var inspectorPresentation: Binding<Bool> {
        Binding(
            get: { inspectorIsPresented },
            set: { newValue in
                guard newValue != inspectorIsPresented else { return }
                if newValue { inspectorRevealGeneration &+= 1 }
                performVisibilityUpdate {
                    inspectorIsPresented = newValue
                }
            }
        )
    }

    @ViewBuilder private func navigationContent(selectedResourceType: Binding<ResourceType?>) -> some View {
        let usesCompactSideColumns = WorkspaceGeometry.usesCompactSideColumns(windowWidth: workspaceWidth)
        let availableBrowserWidth = WorkspaceGeometry.browserWidth(
            windowWidth: workspaceWidth,
            sidebarWidth: splitVisibility == .detailOnly ? 0 : renderedSidebarWidth,
            inspectorWidth: !usesCompactSideColumns && inspectorIsPresented
                ? renderedInspectorWidth
                : 0
        )
        let workspace = NavigationSplitView(columnVisibility: $splitVisibility) {
            SidebarView(selectedResourceType: selectedResourceType) {
                performVisibilityUpdate { paletteIsPresented = true }
            }
            .navigationSplitViewColumnWidth(
                min: WorkspaceGeometry.sidebarMinimumWidth,
                ideal: usesCompactSideColumns ? WorkspaceGeometry.sidebarMinimumWidth : WorkspaceGeometry.sidebarIdealWidth,
                max: usesCompactSideColumns ? WorkspaceGeometry.sidebarMinimumWidth : WorkspaceGeometry.sidebarMaximumWidth
            )
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { width in
                let budgetWidth = WorkspaceGeometry.quantizedMeasuredWidth(width)
                if renderedSidebarWidth != budgetWidth {
                    renderedSidebarWidth = budgetWidth
                }
            }
        } detail: {
            ResourceBrowserView(
                inspectorIsPresented: inspectorPresentation,
                onRequestDelete: requestDelete(for:),
                availableColumnWidth: availableBrowserWidth,
                focusFilterNonce: commandRouter.resourceFilterFocusCount,
                openCustomNamespace: { performVisibilityUpdate { customNamespacePresented = true } },
                openContextManager: { performVisibilityUpdate { contextManagerPresented = true } }
            )
        }
        .navigationSplitViewStyle(.balanced)

        if usesCompactSideColumns {
            workspace
                .sheet(isPresented: inspectorPresentation) {
                    let selected = store.singleSelectedResource
                    NavigationStack {
                        ResourceInspectorView(
                            resource: selected,
                            type: store.selectedResourceType,
                            events: store.events,
                            isPresented: inspectorIsPresented,
                            presentationGeneration: inspectorRevealGeneration,
                            section: $inspectorSection,
                            bypassRevealDelay: true
                        )
                        .navigationTitle(selected?.name ?? "Inspector")
                        .frame(
                            minWidth: WorkspaceGeometry.compactInspectorMinimumWidth,
                            idealWidth: WorkspaceGeometry.compactInspectorIdealWidth,
                            minHeight: WorkspaceGeometry.compactInspectorMinimumHeight,
                            idealHeight: WorkspaceGeometry.compactInspectorIdealHeight
                        )
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { inspectorPresentation.wrappedValue = false }
                                    .keyboardShortcut(.defaultAction)
                                    .accessibilityLabel("Done")
                                    .accessibilityHint("Closes the resource inspector sheet")
                                    .accessibilityIdentifier("inspector.compactDoneButton")
                            }
                        }
                    }
                    .onExitCommand { inspectorPresentation.wrappedValue = false }
                }
        } else {
            let leftMinWidth = (splitVisibility == .detailOnly ? 0 : WorkspaceGeometry.sidebarMinimumWidth) + WorkspaceGeometry.browserMinimumWidth
            HSplitView {
                workspace
                    .frame(minWidth: leftMinWidth)
                    .layoutPriority(1)

                ResourceInspectorView(
                    resource: store.singleSelectedResource,
                    type: store.selectedResourceType,
                    events: store.events,
                    isPresented: inspectorIsPresented,
                    presentationGeneration: inspectorRevealGeneration,
                    section: $inspectorSection
                )
                .frame(
                    minWidth: inspectorIsPresented ? WorkspaceGeometry.inspectorMinimumWidth : 0,
                    idealWidth: inspectorIsPresented ? WorkspaceGeometry.inspectorIdealWidth : 0,
                    maxWidth: inspectorIsPresented ? WorkspaceGeometry.inspectorMaximumWidth : 0,
                    maxHeight: .infinity,
                    alignment: .topLeading
                )
                .opacity(inspectorIsPresented ? 1 : 0)
                .allowsHitTesting(inspectorIsPresented)
                .disabled(!inspectorIsPresented)
                .accessibilityHidden(!inspectorIsPresented)
                .background(
                    accessibilityReduceTransparency || colorSchemeContrast == .increased
                        ? AnyShapeStyle(WindowBackgroundShapeStyle.windowBackground)
                        : AnyShapeStyle(Material.regularMaterial)
                )
                .overlay(alignment: .leading) {
                    if inspectorIsPresented && colorSchemeContrast == .increased {
                        Rectangle()
                            .fill(Color.primary.opacity(0.35))
                            .frame(width: 1)
                    }
                }
                .clipped()
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.width
                } action: { width in
                    guard inspectorIsPresented else { return }
                    let budgetWidth = WorkspaceGeometry.quantizedMeasuredWidth(width)
                    if renderedInspectorWidth != budgetWidth {
                        renderedInspectorWidth = budgetWidth
                    }
                }
            }
        }
    }

    private var rootPresentations: RootPresentations {
        RootPresentations(
            deleteTarget: $deleteTarget,
            restartTarget: $restartTarget,
            rollbackConfirmation: $rollbackConfirmation,
            cronJobTarget: $cronJobTarget,
            cordonTarget: $cordonTarget,
            uncordonTarget: $uncordonTarget,
            paletteIsPresented: $paletteIsPresented,
            activeResourceSheet: $activeResourceSheet,
            portForwardListPresented: $portForwardListPresented,
            benchmarkHistory: benchmarkHistory,
            resourceSelectorsPresented: $resourceSelectorsPresented,
            manifestImportPresented: $manifestImportPresented,
            pulsePresented: $pulsePresented,
            accessCheckPresented: $accessCheckPresented,
            navigationHelpPresented: $navigationHelpPresented,
            hostSSHPresented: $hostSSHPresented
        )
    }

    private struct RootPresentations: ViewModifier {
        fileprivate static let imageScannableKinds: Set<String> = ["Pod", "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "ReplicationController", "Job", "CronJob"]
        @Environment(ClusterStore.self) private var store
        @Binding var deleteTarget: DeleteConfirmationTarget?
        @Binding var restartTarget: SingleResourceConfirmationTarget?
        @Binding var rollbackConfirmation: Bool
        @Binding var cronJobTarget: SingleResourceConfirmationTarget?
        @Binding var cordonTarget: SingleResourceConfirmationTarget?
        @Binding var uncordonTarget: SingleResourceConfirmationTarget?
        @Binding var paletteIsPresented: Bool
        @Binding var activeResourceSheet: ResourceSheet?
        @Binding var portForwardListPresented: Bool
        let benchmarkHistory: BenchmarkHistoryStore
        @Binding var resourceSelectorsPresented: Bool
        @Binding var manifestImportPresented: Bool
        @Binding var pulsePresented: Bool
        @Binding var accessCheckPresented: Bool
        @Binding var navigationHelpPresented: Bool
        @Binding var hostSSHPresented: Bool

        private var resourceSheetBinding: Binding<Bool> {
            Binding(
                get: { activeResourceSheet != nil },
                set: { if !$0 { activeResourceSheet = nil } }
            )
        }

        func body(content: Content) -> some View {
            content
        .confirmationDialog(
            deleteTarget.map { "Delete \($0.summary)?" } ?? "Delete selected resources?",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { target in
            Button("Delete", role: .destructive) {
                Task { await store.deleteResources(ids: target.ids) }
            }
        } message: { target in
            Text("This deletes \(target.summary) in context “\(target.contextName)”.")
        }
        .confirmationDialog(
            restartTarget.map { "Restart \($0.kind) “\($0.resource.name)”?" } ?? "Restart selected workload?",
            isPresented: Binding(get: { restartTarget != nil }, set: { if !$0 { restartTarget = nil } }),
            titleVisibility: .visible,
            presenting: restartTarget
        ) { _ in
            Button("Restart", role: .destructive) { Task { await store.restartSelected() } }
        } message: { target in
            let scope = target.resource.namespace.map { " in namespace “\($0)”" } ?? ""
            Text("K9k updates the Pod template restart timestamp for \(target.kind) “\(target.resource.name)”\(scope) in context “\(target.contextName)”.")
        }
        .confirmationDialog("Roll back selected Deployment?", isPresented: $rollbackConfirmation, titleVisibility: .visible) {
            Button("Roll Back", role: .destructive) { Task { await store.rollbackSelected() } }
        } message: {
            Text(store.selectedRollbackDescription ?? "K9k will replace this Deployment's Pod template with the selected inactive ReplicaSet revision.")
        }
        .confirmationDialog(
            cronJobTarget.map { "Trigger CronJob “\($0.resource.name)”?" } ?? "Trigger selected CronJob?",
            isPresented: Binding(get: { cronJobTarget != nil }, set: { if !$0 { cronJobTarget = nil } }),
            titleVisibility: .visible,
            presenting: cronJobTarget
        ) { _ in
            Button("Create Job", role: .destructive) { Task { await store.triggerSelectedCronJob() } }
        } message: { target in
            let scope = target.resource.namespace.map { " in namespace “\($0)”" } ?? ""
            Text("K9k will create one Job from CronJob “\(target.resource.name)”\(scope) in context “\(target.contextName)”.")
        }
        .confirmationDialog(
            cordonTarget.map { "Cordon Node “\($0.resource.name)”?" } ?? "Cordon selected node?",
            isPresented: Binding(get: { cordonTarget != nil }, set: { if !$0 { cordonTarget = nil } }),
            titleVisibility: .visible,
            presenting: cordonTarget
        ) { _ in
            Button("Cordon", role: .destructive) { Task { await store.setSelectedNodeUnschedulable(true) } }
        } message: { target in
            Text("New Pods will not schedule onto Node “\(target.resource.name)” in context “\(target.contextName)”. Existing Pods are not evicted.")
        }
        .confirmationDialog(
            uncordonTarget.map { "Uncordon Node “\($0.resource.name)”?" } ?? "Uncordon selected node?",
            isPresented: Binding(get: { uncordonTarget != nil }, set: { if !$0 { uncordonTarget = nil } }),
            titleVisibility: .visible,
            presenting: uncordonTarget
        ) { _ in
            Button("Uncordon") { Task { await store.setSelectedNodeUnschedulable(false) } }
        } message: { target in
            Text("Node “\(target.resource.name)” in context “\(target.contextName)” will become schedulable for new Pods again.")
        }
        .sheet(isPresented: $paletteIsPresented) { CommandPaletteView(isPresented: $paletteIsPresented) }
        .sheet(item: $activeResourceSheet) { sheet in
            switch sheet {
            case .logs(let resource):
                LogStreamView(resource: resource)
            case .portForward(let resource):
                PortForwardView(resource: resource, isPresented: resourceSheetBinding)
            case .terminal(let resource, let mode):
                TerminalSessionView(resource: resource, initialMode: mode)
            case .podFileTransfer(let resource):
                PodFileTransferView(resource: resource)
            case .imageScan(let resource):
                ImageScanView(resource: resource)
            case .manifestEditor(let resource, let type):
                ManifestEditorView(resource: resource, type: type)
            case .relationships(let resource, let type):
                RelationshipGraphView(resource: resource, type: type)
            case .scale(let resource, let type):
                ScaleWorkloadView(resource: resource, type: type, isPresented: resourceSheetBinding)
            case .nodeDrain(let node):
                NodeDrainView(node: node, isPresented: resourceSheetBinding)
            case .nodeShell(let node):
                NodeShellView(node: node, isPresented: resourceSheetBinding)
            case .debug(let resource):
                DebugContainerView(resource: resource, isPresented: resourceSheetBinding)
            case .plugin(let plugin, let resource, let type):
                K9sPluginRunnerView(plugin: plugin, resource: resource, type: type)
            }
        }
        .sheet(isPresented: $portForwardListPresented) { PortForwardListView(isPresented: $portForwardListPresented, benchmarkHistory: benchmarkHistory) }
        .sheet(isPresented: $resourceSelectorsPresented) { ResourceSelectorsView(isPresented: $resourceSelectorsPresented) }
        .sheet(isPresented: $manifestImportPresented) { ManifestWorkspaceView() }
        .sheet(isPresented: $pulsePresented, onDismiss: { store.clearPulseDrilldown() }) {
            PulseView(isPresented: $pulsePresented, drilldownTarget: store.pulseDrilldownTarget)
        }
        .sheet(isPresented: $accessCheckPresented, onDismiss: { store.clearAccessCheckPrefill() }) {
            AccessCheckView(
                initialType: store.selectedResourceType,
                initialResource: store.singleSelectedResource,
                prefill: store.accessCheckPrefill
            )
        }
        .sheet(isPresented: $navigationHelpPresented) { NavigationHelpView(isPresented: $navigationHelpPresented) }
        .sheet(isPresented: $hostSSHPresented) { HostSSHTerminalView() }
        .alert("K9k could not complete the request", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(SensitiveMetadataRedactor.redactDiagnosticText(store.errorMessage ?? "")) }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("Context", selection: Binding(get: { store.selectedContext?.id ?? "" }, set: { id in if let context = store.contexts.first(where: { $0.id == id }) { Task { await store.selectContext(context) } } })) {
                if store.selectedContext == nil {
                    Text(store.contexts.isEmpty ? "No Kubeconfig" : "Select Context…").tag("")
                }
                ForEach(store.contexts) { context in Text(context.name).tag(context.id) }
            }
            .labelsHidden()
            .frame(minWidth: 160, idealWidth: 230, maxWidth: 300)
            .disabled(store.contexts.isEmpty || store.isSelectingContext)
            .help(store.selectedContext.map { "Kubernetes context: \($0.name)" } ?? (store.contexts.isEmpty ? "No kubeconfig loaded" : "Select a Kubernetes context"))
            .accessibilityLabel("Kubernetes context")
            .accessibilityValue(store.selectedContext?.name ?? (store.contexts.isEmpty ? "No kubeconfig loaded" : "No context selected"))
            .accessibilityHint("Switches the active Kubernetes cluster context")
            .accessibilityIdentifier("toolbar.contextPicker")
        }
        ToolbarItem(placement: .principal) {
            Picker("Namespace", selection: Binding(get: { store.selectedNamespace }, set: { store.selectedNamespace = $0 })) {
                ForEach(store.orderedNamespaces, id: \.self) { namespace in
                    let isFavorite = store.favoriteNamespaces.contains(namespace)
                    Text(isFavorite ? "★ \(namespace)" : namespace)
                        .accessibilityLabel(isFavorite ? "\(namespace), favourite namespace" : namespace)
                        .tag(namespace)
                }
            }
            .labelsHidden()
            .frame(minWidth: 150, idealWidth: 190, maxWidth: 240)
            .disabled(!store.connectionState.isConnected)
            .help("Namespace scope: \(store.selectedNamespace)")
            .accessibilityLabel("Namespace scope")
            .accessibilityValue(store.selectedNamespace)
            .accessibilityHint("Filters cluster resources to the selected Kubernetes namespace")
            .accessibilityIdentifier("toolbar.namespacePicker")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { Task { await store.navigateBack() } } label: { Label("Go Back", systemImage: "chevron.left") }
                .disabled(!store.canNavigateBack)
                .help("Go to the previous resource list (⌘[)")
                .accessibilityLabel("Go Back")
                .accessibilityHint("Returns to the previous resource list in the active Kubernetes context")
                .accessibilityIdentifier("toolbar.backButton")
            Button { Task { await store.navigateForward() } } label: { Label("Go Forward", systemImage: "chevron.right") }
                .disabled(!store.canNavigateForward)
                .help("Go to the next resource list (⌘])")
                .accessibilityLabel("Go Forward")
                .accessibilityHint("Advances to the next resource list in the active Kubernetes context")
                .accessibilityIdentifier("toolbar.forwardButton")
            Button { refreshWorkspace() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(store.isLoading || store.isSelectingContext)
                .help("Refresh resource list or retry connection (⌘R)")
                .accessibilityLabel(store.connectionState == .ready ? "Refresh Resources" : "Reload Kubeconfig")
                .accessibilityHint(store.connectionState == .ready ? "Reloads namespaces and the current Kubernetes resource list" : "Re-reads kubeconfig and retries the cluster connection")
                .accessibilityIdentifier("toolbar.refreshButton")
            let namespaceMenu = NamespaceFavoritesMenu(
                selectedNamespace: store.selectedNamespace,
                favoriteNamespaces: store.favoriteNamespaces,
                availableNamespaces: store.namespaces
            )
            Menu("Namespace") {
                Button("Enter Namespace…") { performVisibilityUpdate { customNamespacePresented = true } }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.namespaceMenu.enterCustom")
                Button("Reload Namespaces") { Task { await store.loadNamespaces() } }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.namespaceMenu.reload")
                if let toggle = namespaceMenu.toggle {
                    Divider()
                    Button(toggle.title) { store.toggleFavoriteNamespace(toggle.namespace) }
                        .accessibilityIdentifier("toolbar.namespaceMenu.toggleFavorite")
                }
                if namespaceMenu.showsDivider || (!namespaceMenu.favorites.isEmpty && namespaceMenu.toggle == nil) {
                    Divider()
                }
                ForEach(namespaceMenu.favorites, id: \.self) { namespace in
                    Button {
                        store.selectedNamespace = namespace
                    } label: {
                        if namespace == store.selectedNamespace {
                            Label(namespace, systemImage: "checkmark")
                        } else {
                            Text(namespace)
                        }
                    }
                }
            }
            .disabled(!store.connectionState.isConnected)
            .help(!store.connectionState.isConnected
                  ? "Connect to a cluster to enter or reload namespaces."
                  : "Enter a custom namespace (⌥⌘N), reload namespaces, or switch favourites")
            .accessibilityLabel("Namespace actions")
            .accessibilityHint("Enter a custom namespace, reload namespaces, or choose a favourite namespace")
            .accessibilityIdentifier("toolbar.namespaceMenu")
            Button { performVisibilityUpdate { resourceSelectorsPresented = true } } label: { Label("Filter Resources", systemImage: "line.3.horizontal.decrease.circle") }
                .disabled(!store.connectionState.isConnected)
                .help("Filter the current Kubernetes resource list with label or field selectors (⇧⌘F)")
                .accessibilityLabel("Kubernetes Selectors")
                .accessibilityValue((!store.labelSelector.isEmpty || !store.fieldSelector.isEmpty) ? "Active" : "None")
                .accessibilityHint("Opens server-side label and field selector filters")
                .accessibilityIdentifier("toolbar.selectorsButton")
            Button { performVisibilityUpdate { manifestImportPresented = true } } label: { Label("Import Manifest", systemImage: "square.and.arrow.down") }
                .disabled(store.isReadOnly || !store.connectionState.isConnected)
                .help(store.isReadOnly ? "Import Manifest is unavailable while Read-only Mode is enabled" : "Import and preview Kubernetes manifests")
                .accessibilityLabel("Import Manifest")
                .accessibilityHint(store.isReadOnly ? "Unavailable while Read-only Mode is enabled" : "Opens the Manifest Workspace to preview and apply manifests")
                .accessibilityIdentifier("toolbar.importManifestButton")
            Button { performVisibilityUpdate { paletteIsPresented = true } } label: { Label("Open Command Palette", systemImage: "command") }
                .help("Open Command Palette (⌘K)")
                .accessibilityLabel("Command Palette")
                .accessibilityHint("Opens keyboard search for resources, contexts, namespaces, and commands")
                .accessibilityIdentifier("toolbar.commandPaletteButton")
            Button { performVisibilityUpdate { navigationHelpPresented = true } } label: { Label("Navigation Help", systemImage: "questionmark.circle") }
                .help("Open navigation and command help (⌘?)")
                .accessibilityLabel("Keyboard and Navigation Help")
                .accessibilityHint("Opens the keyboard shortcut reference and recent resource navigation")
                .accessibilityIdentifier("toolbar.navigationHelpButton")
            Button { inspectorPresentation.wrappedValue.toggle() } label: { Label("Toggle Inspector", systemImage: "sidebar.right") }
                .help("Show or hide inspector (⌥⌘I)")
                .accessibilityLabel(inspectorIsPresented ? "Hide Inspector" : "Show Inspector")
                .accessibilityValue(inspectorIsPresented ? "Shown" : "Hidden")
                .accessibilityHint("Shows or hides the resource detail inspector panel")
                .accessibilityIdentifier("toolbar.toggleInspectorButton")
            Menu {
                Button("Copy Name", action: store.copySelectedName).disabled(store.selectedResources.isEmpty)
                Button("Edit Manifest…") {
                    if let resource = store.singleSelectedResource, let type = store.selectedResourceType {
                        performVisibilityUpdate { activeResourceSheet = .manifestEditor(resource, type) }
                    }
                }
                .disabled(!store.hasSelectedManifest)
                Button("View Relationships…") {
                    if let resource = store.singleSelectedResource, let type = store.selectedResourceType {
                        performVisibilityUpdate { activeResourceSheet = .relationships(resource, type) }
                    }
                }
                .disabled(store.singleSelectedResource == nil || store.selectedResourceType == nil)
                if let type = store.selectedResourceType, let resource = store.singleSelectedResource {
                    let jumps = store.customJumps(for: type)
                    if !jumps.isEmpty {
                        Menu("Custom Jump") {
                            ForEach(jumps) { jump in
                                Button("\(jump.targetGVR)") { Task { await store.performCustomJump(jump, from: resource, type: type) } }
                            }
                        }
                    }
                    let plugins = store.plugins(for: type)
                    if !plugins.isEmpty {
                        let pluginsDisabled = store.isReadOnly || store.isDisposableOnly
                        Menu("K9s Plugins") {
                            ForEach(plugins) { plugin in
                                Button(plugin.name) {
                                    performVisibilityUpdate { activeResourceSheet = .plugin(plugin, resource, type) }
                                }
                            }
                        }
                        .disabled(pluginsDisabled)
                        .help(pluginsDisabled
                            ? "K9s plugins are disabled in Read-only and Disposable-only modes."
                            : "Run a configured K9s plugin against this resource")
                    }
                }
                if let resource = store.singleSelectedResource, resource.kind == "Pod" {
                    Button("View Logs") { performVisibilityUpdate { activeResourceSheet = .logs(resource) } }
                    Button("Port Forward…") { performVisibilityUpdate { activeResourceSheet = .portForward(resource) } }
                        .disabled(store.isReadOnly)
                    Button("Open Terminal…") { performVisibilityUpdate { activeResourceSheet = .terminal(resource, .shell) } }
                        .disabled(store.isReadOnly)
                    Button("Attach…") { performVisibilityUpdate { activeResourceSheet = .terminal(resource, .attach) } }
                        .disabled(store.isReadOnly)
                    Button("Debug Container…") { performVisibilityUpdate { activeResourceSheet = .debug(resource) } }
                        .disabled(store.isReadOnly)
                    Button("File Transfer…") { performVisibilityUpdate { activeResourceSheet = .podFileTransfer(resource) } }
                        .disabled(store.isReadOnly)
                }
                if let resource = store.singleSelectedResource, RootPresentations.imageScannableKinds.contains(resource.kind) {
                    Button("Image Scan…") { performVisibilityUpdate { activeResourceSheet = .imageScan(resource) } }
                }
                if let resource = store.singleSelectedResource, resource.kind == "Service" {
                    Button("Port Forward…") { performVisibilityUpdate { activeResourceSheet = .portForward(resource) } }
                        .disabled(store.isReadOnly)
                }
                if let cronJob = store.selectedCronJobResource {
                    Button("Trigger CronJob…", role: .destructive) {
                        performVisibilityUpdate {
                            cronJobTarget = SingleResourceConfirmationTarget(
                                resource: cronJob,
                                kind: cronJob.kind,
                                contextName: store.selectedContext?.name ?? "the active context"
                            )
                        }
                    }
                    .disabled(store.isReadOnly)
                }
                if store.isSelectedResourceScalable,
                   let target = store.selectedScalableResource,
                   let type = store.selectedResourceType {
                    Button("Scale…") { performVisibilityUpdate { activeResourceSheet = .scale(target, type) } }
                        .disabled(store.isReadOnly)
                }
                if store.isSelectedResourceRestartable, let target = store.singleSelectedResource {
                    Button("Restart…", role: .destructive) {
                        performVisibilityUpdate {
                            restartTarget = SingleResourceConfirmationTarget(
                                resource: target,
                                kind: target.kind,
                                contextName: store.selectedContext?.name ?? "the active context"
                            )
                        }
                    }
                    .disabled(store.isReadOnly)
                }
                if store.selectedRollbackDescription != nil {
                    Button("Roll Back to This Revision…", role: .destructive) {
                        performVisibilityUpdate { rollbackConfirmation = true }
                    }
                    .disabled(store.isReadOnly)
                }
                if let node = store.selectedNodeResource {
                    if node.raw?.objectValue?["spec"]?.objectValue?["unschedulable"]?.boolValue == true {
                        Button("Uncordon…") {
                            performVisibilityUpdate {
                                uncordonTarget = SingleResourceConfirmationTarget(
                                    resource: node,
                                    kind: node.kind,
                                    contextName: store.selectedContext?.name ?? "the active context"
                                )
                            }
                        }
                        .disabled(store.isReadOnly)
                    } else {
                        Button("Cordon…", role: .destructive) {
                            performVisibilityUpdate {
                                cordonTarget = SingleResourceConfirmationTarget(
                                    resource: node,
                                    kind: node.kind,
                                    contextName: store.selectedContext?.name ?? "the active context"
                                )
                            }
                        }
                        .disabled(store.isReadOnly)
                    }
                    Button("Drain…") { performVisibilityUpdate { activeResourceSheet = .nodeDrain(node) } }
                        .disabled(store.isReadOnly || node.raw?.objectValue?["spec"]?.objectValue?["unschedulable"]?.boolValue != true)
                    Button("Node Shell…") { performVisibilityUpdate { activeResourceSheet = .nodeShell(node) } }
                        .disabled(store.isReadOnly)
                }
                Divider()
                Button("Check Access…") { performVisibilityUpdate { accessCheckPresented = true } }
                    .disabled(!store.connectionState.isConnected || store.selectedResourceType == nil)
                    .accessibilityIdentifier("toolbar.actions.checkAccess")
                Button("Effective RBAC…") { performVisibilityUpdate { effectiveRBACPresented = true } }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.actions.effectiveRBAC")
                Button("Pulse…") { performVisibilityUpdate { pulsePresented = true } }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.actions.pulse")
                Button("Helm Releases") { Task { await store.openHelmReleases() } }
                    .disabled(!store.connectionState.isConnected)
                Button("Active Port Forwards…") { performVisibilityUpdate { portForwardListPresented = true } }
                    .disabled(!store.connectionState.isConnected)
                Button("Host SSH…") { performVisibilityUpdate { hostSSHPresented = true } }
                Toggle("Read-only Mode", isOn: Binding(get: { store.isReadOnly }, set: { store.isReadOnly = $0 }))
                    .accessibilityHint("Blocks mutating Kubernetes operations locally and in k9k-core")
                    .accessibilityIdentifier("toolbar.actions.readOnlyToggle")
                Button("Delete…", role: .destructive) { requestDelete(for: store.selectedResources) }
                    .disabled(!store.canDeleteSelected)
            } label: { Label("Resource Actions", systemImage: "ellipsis.circle") }
            .help("Selected resource actions, diagnostics, and Read-only Mode (⌥⌘L)")
            .accessibilityLabel("Resource Actions")
            .accessibilityValue(store.isReadOnly ? "Read-only Mode enabled" : "Writable mode")
            .accessibilityHint("Opens actions for the selected Kubernetes resource, access checks, and Read-only Mode")
            .accessibilityIdentifier("toolbar.resourceActionsMenu")
        }
    }
}
