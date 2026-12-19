import Foundation
import SwiftUI

struct K9kRootView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @State private var inspectorIsPresented = true
    @State private var inspectorSection: ResourceInspectorView.InspectorSection = .overview
    @State private var inspectorRevealGeneration = 0
    @State private var workspaceWidth = WorkspaceGeometry.defaultWindowWidth
    @State private var renderedSidebarWidth = WorkspaceGeometry.sidebarMinimumWidth
    @State private var renderedInspectorWidth = WorkspaceGeometry.inspectorMinimumWidth
    @State private var compactLayoutIsActive = false
    @State private var paletteIsPresented = false
    @State private var destructiveConfirmation = false
    @State private var logsPresented = false
    @State private var portForwardPresented = false
    @State private var scalePresented = false
    @State private var restartConfirmation = false
    @State private var rollbackConfirmation = false
    @State private var cronJobTriggerConfirmation = false
    @State private var terminalPresented = false
    @State private var terminalMode: PodTerminalMode = .shell
    @State private var podFileTransferPresented = false
    @State private var imageScanPresented = false
    @State private var manifestEditorPresented = false
    @State private var relationshipsPresented = false
    @State private var nodeCordonConfirmation = false
    @State private var nodeDrainPresented = false
    @State private var nodeShellPresented = false
    @State private var debugPresented = false
    @State private var portForwardListPresented = false
    @State private var benchmarkHistory = BenchmarkHistoryStore()
    @State private var resourceSelectorsPresented = false
    @State private var pluginToRun: K9sPlugin?
    @State private var manifestImportPresented = false
    @State private var pulsePresented = false
    @State private var accessCheckPresented = false
    @State private var effectiveRBACPresented = false
    @State private var navigationHelpPresented = false
    @State private var hostSSHPresented = false
    @State private var customNamespacePresented = false
    @State private var contextManagerPresented = false

    var body: some View {
        @Bindable var store = store
        let selectionHydration = SelectionHydration(
            contextID: store.selectedContext?.id,
            resourceTypeID: store.selectedResourceType?.id,
            selectedResourceIDs: store.selectedResources
        )
        navigationContent(selectedResourceType: $store.selectedResourceType)
        .toolbar { toolbar }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            workspaceWidth = width
            let compact = WorkspaceGeometry.usesCompactSideColumns(windowWidth: width)
            guard compact != compactLayoutIsActive else { return }
            compactLayoutIsActive = compact

            // Do not turn a restored wide inspector into an unsolicited
            // modal sheet when the app first lands on a compact display.
            // Once compact, an explicit inspector action opens the contained
            // sheet and subsequent geometry updates leave it alone.
            if compact, inspectorIsPresented {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    inspectorIsPresented = false
                }
            }
        }
        .task { await store.connectIfNeeded() }
        .onChange(of: store.selectedContext?.id) { oldContextID, newContextID in
            guard oldContextID != newContextID else { return }
            dismissContextScopedPresentations()
        }
        .onChange(of: store.discoveredResources) { _, _ in
            guard !store.isTransitioningWorkspace else { return }
            store.ensureDefaultResourceSelection()
        }
        .onChange(of: store.selectedResourceType) { _, newValue in
            guard newValue != nil, !store.isTransitioningWorkspace, store.connectionState == .ready else { return }
            Task { await store.loadResources() }
        }
        .onChange(of: store.selectedNamespace) { _, _ in
            guard !store.isTransitioningWorkspace, store.connectionState == .ready, store.selectedResourceType != nil else { return }
            Task { await store.loadResources() }
        }
        .onChange(of: commandRouter.dispatchCount) { _, _ in
            while let command = commandRouter.consume() {
                handleWorkspaceCommand(command)
            }
        }
        .task(id: selectionHydration) {
            // Selection hydration is ordinary data work, not part of the
            // inspector animation. Starting it immediately removes a fixed
            // 300 ms penalty from every row click. task(id:) cancels the
            // previous selection's work, while the store revalidates the
            // selected resource after each awaited backend request.
            guard !Task.isCancelled,
                  selectionHydration == currentSelectionHydration else { return }
            await store.loadSelectedResourceSummary(for: selectionHydration.selectedResourceIDs.first)
        }
        .onChange(of: store.pulseDrilldownTarget) { _, target in
            if target != nil { pulsePresented = true }
        }
        .onChange(of: store.accessCheckPrefill) { _, prefill in
            if prefill != nil { accessCheckPresented = true }
        }
        .modifier(rootPresentations(
            destructiveConfirmation: $destructiveConfirmation,
            restartConfirmation: $restartConfirmation,
            rollbackConfirmation: $rollbackConfirmation,
            cronJobTriggerConfirmation: $cronJobTriggerConfirmation,
            nodeCordonConfirmation: $nodeCordonConfirmation,
            paletteIsPresented: $paletteIsPresented,
            logsPresented: $logsPresented,
            portForwardPresented: $portForwardPresented,
            portForwardListPresented: $portForwardListPresented,
            benchmarkHistory: benchmarkHistory,
            scalePresented: $scalePresented,
            terminalPresented: $terminalPresented,
            terminalMode: $terminalMode,
            manifestEditorPresented: $manifestEditorPresented,
            relationshipsPresented: $relationshipsPresented,
            nodeDrainPresented: $nodeDrainPresented,
            nodeShellPresented: $nodeShellPresented,
            debugPresented: $debugPresented,
            resourceSelectorsPresented: $resourceSelectorsPresented,
            pluginToRun: $pluginToRun,
            manifestImportPresented: $manifestImportPresented,
            pulsePresented: $pulsePresented,
            accessCheckPresented: $accessCheckPresented,
            navigationHelpPresented: $navigationHelpPresented,
            imageScanPresented: $imageScanPresented,
            hostSSHPresented: $hostSSHPresented
        ))
        .sheet(isPresented: $podFileTransferPresented) {
            if let resource = store.resource(for: store.selectedResources.first) {
                PodFileTransferView(resource: resource)
            }
        }
        .sheet(isPresented: $imageScanPresented) {
            if let resource = store.resource(for: store.selectedResources.first) {
                ImageScanView(resource: resource)
            }
        }
        .sheet(isPresented: $effectiveRBACPresented) {
            EffectiveRBACView(initialResource: store.resource(for: store.selectedResources.first))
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
            destructiveConfirmation = false
            restartConfirmation = false
            rollbackConfirmation = false
            cronJobTriggerConfirmation = false
            nodeCordonConfirmation = false
            logsPresented = false
            portForwardPresented = false
            scalePresented = false
            terminalPresented = false
            podFileTransferPresented = false
            imageScanPresented = false
            manifestEditorPresented = false
            relationshipsPresented = false
            nodeDrainPresented = false
            nodeShellPresented = false
            debugPresented = false
            resourceSelectorsPresented = false
            pluginToRun = nil
            manifestImportPresented = false
            accessCheckPresented = false
            effectiveRBACPresented = false
            customNamespacePresented = false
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
            guard store.isSelectedResourcePod else { return }
            performVisibilityUpdate { logsPresented = true }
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
            guard !store.isLoading && !store.isSelectingContext else { return }
            if store.connectionState == .ready {
                Task { await store.loadResources() }
            } else {
                Task { await store.reloadKubeconfig() }
            }
        }
    }

    /// Includes cluster and GVR identity so a same-UID selection reached
    /// through a context or navigation change cannot reuse stale hydration.
    private struct SelectionHydration: Equatable {
        let contextID: String?
        let resourceTypeID: String?
        let selectedResourceIDs: Set<ResourceSummary.ID>
    }

    /// Records the transition before presenting the native inspector so its
    /// content can distinguish a real reveal from an ordinary row change.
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
            SidebarView(selectedResourceType: selectedResourceType) { paletteIsPresented = true }
                // Kubernetes names, namespaces, and custom resources are often
                // long; a narrow Finder-like sidebar hides the operational
                // context people need while scanning a cluster.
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
                destructiveConfirmation: $destructiveConfirmation,
                availableColumnWidth: availableBrowserWidth,
                focusFilterNonce: commandRouter.resourceFilterFocusCount,
                openCustomNamespace: { customNamespacePresented = true },
                openContextManager: { contextManagerPresented = true }
            )
        }
        .navigationSplitViewStyle(.balanced)

        if usesCompactSideColumns {
            workspace
                .sheet(isPresented: inspectorPresentation) {
                    NavigationStack {
                        ResourceInspectorView(
                            resource: store.resource(for: store.selectedResources.first),
                            type: store.selectedResourceType,
                            events: store.events,
                            isPresented: inspectorIsPresented,
                            presentationGeneration: inspectorRevealGeneration,
                            section: $inspectorSection
                        )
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
            // Tahoe can lay out a native .inspector partly beyond its owning
            // window even when the declared column minimum mathematically
            // fits. An in-flow HSplitView preserves the same resizable
            // trailing-inspector interaction while making the window itself
            // the hard clipping and sizing boundary. Keep the panel mounted
            // at zero width when collapsed so its prepared overview and tab
            // selection survive repeated toggles and the browser is never
            // reparented into a different layout hierarchy.
            HSplitView {
                workspace
                    .frame(minWidth: WorkspaceGeometry.sidebarMinimumWidth + WorkspaceGeometry.browserMinimumWidth)
                    .layoutPriority(1)

                ResourceInspectorView(
                    resource: store.resource(for: store.selectedResources.first),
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

    private func rootPresentations(
        destructiveConfirmation: Binding<Bool>, restartConfirmation: Binding<Bool>, rollbackConfirmation: Binding<Bool>, cronJobTriggerConfirmation: Binding<Bool>, nodeCordonConfirmation: Binding<Bool>,
        paletteIsPresented: Binding<Bool>, logsPresented: Binding<Bool>, portForwardPresented: Binding<Bool>, portForwardListPresented: Binding<Bool>,
        benchmarkHistory: BenchmarkHistoryStore, scalePresented: Binding<Bool>, terminalPresented: Binding<Bool>, terminalMode: Binding<PodTerminalMode>, manifestEditorPresented: Binding<Bool>,
        relationshipsPresented: Binding<Bool>, nodeDrainPresented: Binding<Bool>, nodeShellPresented: Binding<Bool>, debugPresented: Binding<Bool>, resourceSelectorsPresented: Binding<Bool>,
        pluginToRun: Binding<K9sPlugin?>, manifestImportPresented: Binding<Bool>, pulsePresented: Binding<Bool>, accessCheckPresented: Binding<Bool>, navigationHelpPresented: Binding<Bool>, imageScanPresented: Binding<Bool>, hostSSHPresented: Binding<Bool>
    ) -> some ViewModifier {
        RootPresentations(
            destructiveConfirmation: destructiveConfirmation, restartConfirmation: restartConfirmation, rollbackConfirmation: rollbackConfirmation, cronJobTriggerConfirmation: cronJobTriggerConfirmation,
            nodeCordonConfirmation: nodeCordonConfirmation, paletteIsPresented: paletteIsPresented, logsPresented: logsPresented,
            portForwardPresented: portForwardPresented, portForwardListPresented: portForwardListPresented, benchmarkHistory: benchmarkHistory, scalePresented: scalePresented,
            terminalPresented: terminalPresented, terminalMode: terminalMode, manifestEditorPresented: manifestEditorPresented,
            relationshipsPresented: relationshipsPresented, nodeDrainPresented: nodeDrainPresented, nodeShellPresented: nodeShellPresented, debugPresented: debugPresented,
            resourceSelectorsPresented: resourceSelectorsPresented, pluginToRun: pluginToRun, manifestImportPresented: manifestImportPresented, pulsePresented: pulsePresented,
            accessCheckPresented: accessCheckPresented, navigationHelpPresented: navigationHelpPresented, imageScanPresented: imageScanPresented, hostSSHPresented: hostSSHPresented
        )
    }

    private struct RootPresentations: ViewModifier {
        fileprivate static let imageScannableKinds: Set<String> = ["Pod", "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "ReplicationController", "Job", "CronJob"]
        @Environment(ClusterStore.self) private var store
        @Binding var destructiveConfirmation: Bool
        @Binding var restartConfirmation: Bool
        @Binding var rollbackConfirmation: Bool
        @Binding var cronJobTriggerConfirmation: Bool
        @Binding var nodeCordonConfirmation: Bool
        @Binding var paletteIsPresented: Bool
        @Binding var logsPresented: Bool
        @Binding var portForwardPresented: Bool
        @Binding var portForwardListPresented: Bool
        let benchmarkHistory: BenchmarkHistoryStore
        @Binding var scalePresented: Bool
        @Binding var terminalPresented: Bool
        @Binding var terminalMode: PodTerminalMode
        @Binding var manifestEditorPresented: Bool
        @Binding var relationshipsPresented: Bool
        @Binding var nodeDrainPresented: Bool
        @Binding var nodeShellPresented: Bool
        @Binding var debugPresented: Bool
        @Binding var resourceSelectorsPresented: Bool
        @Binding var pluginToRun: K9sPlugin?
        @Binding var manifestImportPresented: Bool
        @Binding var pulsePresented: Bool
        @Binding var accessCheckPresented: Bool
        @Binding var navigationHelpPresented: Bool
        @Binding var imageScanPresented: Bool
        @Binding var hostSSHPresented: Bool

        func body(content: Content) -> some View {
            content
        .confirmationDialog("Delete selected resources?", isPresented: $destructiveConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await store.deleteSelected() } }
        } message: { Text("This changes resources in \(store.selectedContext?.name ?? "the active context").") }
        .confirmationDialog("Restart selected workload?", isPresented: $restartConfirmation, titleVisibility: .visible) {
            Button("Restart", role: .destructive) { Task { await store.restartSelected() } }
        } message: { Text("K9k updates the Pod template restart timestamp, which rolls this workload's Pods.") }
        .confirmationDialog("Roll back selected Deployment?", isPresented: $rollbackConfirmation, titleVisibility: .visible) {
            Button("Roll Back", role: .destructive) { Task { await store.rollbackSelected() } }
        } message: { Text(store.selectedRollbackDescription ?? "K9k will replace this Deployment's Pod template with the selected inactive ReplicaSet revision.") }
        .confirmationDialog("Trigger selected CronJob?", isPresented: $cronJobTriggerConfirmation, titleVisibility: .visible) {
            Button("Create Job", role: .destructive) { Task { await store.triggerSelectedCronJob() } }
        } message: { Text("K9k will create one Job from the CronJob's current template in \(store.selectedContext?.name ?? "the active context").") }
        .confirmationDialog("Cordon selected node?", isPresented: $nodeCordonConfirmation, titleVisibility: .visible) {
            Button("Cordon", role: .destructive) { Task { await store.setSelectedNodeUnschedulable(true) } }
        } message: { Text("New Pods will not schedule onto this node. Existing Pods are not evicted.") }
        .sheet(isPresented: $paletteIsPresented) { CommandPaletteView(isPresented: $paletteIsPresented) }
        .sheet(isPresented: $logsPresented) {
            if let resource = store.resource(for: store.selectedResources.first) { LogStreamView(resource: resource) }
        }
        .sheet(isPresented: $portForwardPresented) {
            if let resource = store.resource(for: store.selectedResources.first) { PortForwardView(resource: resource, isPresented: $portForwardPresented) }
        }
        .sheet(isPresented: $portForwardListPresented) { PortForwardListView(isPresented: $portForwardListPresented, benchmarkHistory: benchmarkHistory) }
        .sheet(isPresented: $scalePresented) { ScaleWorkloadView(isPresented: $scalePresented) }
        .sheet(isPresented: $terminalPresented) {
            if let resource = store.resource(for: store.selectedResources.first) { TerminalSessionView(resource: resource, initialMode: terminalMode) }
        }
        .sheet(isPresented: $manifestEditorPresented) {
            if let resource = store.resource(for: store.selectedResources.first), let type = store.selectedResourceType {
                ManifestEditorView(resource: resource, type: type)
            }
        }
        .sheet(isPresented: $relationshipsPresented) {
            if let resource = store.resource(for: store.selectedResources.first), let type = store.selectedResourceType {
                RelationshipGraphView(resource: resource, type: type)
            }
        }
        .sheet(isPresented: $nodeDrainPresented) {
            if let node = store.selectedNodeResource { NodeDrainView(node: node, isPresented: $nodeDrainPresented) }
        }
        .sheet(isPresented: $nodeShellPresented) {
            if let node = store.selectedNodeResource { NodeShellView(node: node, isPresented: $nodeShellPresented) }
        }
        .sheet(isPresented: $debugPresented) {
            if let resource = store.resource(for: store.selectedResources.first) { DebugContainerView(resource: resource, isPresented: $debugPresented) }
        }
        .sheet(isPresented: $resourceSelectorsPresented) {
            ResourceSelectorsView(isPresented: $resourceSelectorsPresented)
        }
        .sheet(item: $pluginToRun) { plugin in
            if let resource = store.resource(for: store.selectedResources.first) { K9sPluginRunnerView(plugin: plugin, resource: resource) }
        }
        .sheet(isPresented: $manifestImportPresented) { ManifestWorkspaceView() }
        .sheet(isPresented: $pulsePresented, onDismiss: { store.clearPulseDrilldown() }) {
            PulseView(isPresented: $pulsePresented, drilldownTarget: store.pulseDrilldownTarget)
        }
        .sheet(isPresented: $accessCheckPresented, onDismiss: { store.clearAccessCheckPrefill() }) {
            AccessCheckView(
                initialType: store.selectedResourceType,
                initialResource: store.resource(for: store.selectedResources.first),
                prefill: store.accessCheckPrefill
            )
        }
        .sheet(isPresented: $navigationHelpPresented) { NavigationHelpView(isPresented: $navigationHelpPresented) }
        .sheet(isPresented: $hostSSHPresented) { HostSSHTerminalView() }
        .alert("K9k could not complete the request", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(RootDiagnosticsRedactor.redactText(store.errorMessage ?? "")) }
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
            Button {
                if store.connectionState == .ready {
                    Task { await store.loadResources() }
                } else {
                    Task { await store.reloadKubeconfig() }
                }
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(store.isLoading || store.isSelectingContext)
                .help("Refresh resource list or retry connection (⌘R)")
                .accessibilityLabel(store.connectionState == .ready ? "Refresh Resources" : "Reload Kubeconfig")
                .accessibilityHint(store.connectionState == .ready ? "Reloads the current Kubernetes resource list" : "Re-reads kubeconfig and retries the cluster connection")
                .accessibilityIdentifier("toolbar.refreshButton")
            let namespaceMenu = NamespaceFavoritesMenu(selectedNamespace: store.selectedNamespace, favoriteNamespaces: store.favoriteNamespaces)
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
                if !namespaceMenu.favorites.isEmpty {
                    Divider()
                    ForEach(namespaceMenu.favorites, id: \.self) { namespace in
                        Button(namespace) { store.selectedNamespace = namespace }
                    }
                }
            }
            .disabled(!store.connectionState.isConnected && namespaceMenu.isEmpty)
            .help(!store.connectionState.isConnected && namespaceMenu.isEmpty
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
                Button("Edit Manifest…") { manifestEditorPresented = true }
                    .disabled(!store.hasSelectedManifest)
                Button("View Relationships…") { relationshipsPresented = true }
                    .disabled(store.selectedResources.count != 1 || store.selectedResourceType == nil)
                if let type = store.selectedResourceType, let resource = store.resource(for: store.selectedResources.first) {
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
                        Menu("K9s Plugins") {
                            ForEach(plugins) { plugin in
                                Button(plugin.name) { pluginToRun = plugin }
                            }
                        }
                    }
                }
                if let resource = store.resource(for: store.selectedResources.first), resource.kind == "Pod" {
                    Button("View Logs") { logsPresented = true }
                    Button("Port Forward…") { portForwardPresented = true }
                    Button("Open Terminal…") { terminalMode = .shell; terminalPresented = true }
                        .disabled(store.isReadOnly)
                    Button("Attach…") { terminalMode = .attach; terminalPresented = true }
                        .disabled(store.isReadOnly)
                    Button("Debug Container…") { debugPresented = true }
                        .disabled(store.isReadOnly)
                    Button("File Transfer…") { podFileTransferPresented = true }
                        .disabled(store.isReadOnly)
                }
                if let resource = store.resource(for: store.selectedResources.first), RootPresentations.imageScannableKinds.contains(resource.kind) {
                    Button("Image Scan…") { imageScanPresented = true }
                }
                if let resource = store.resource(for: store.selectedResources.first), resource.kind == "Service" {
                    Button("Port Forward…") { portForwardPresented = true }
                }
                if store.selectedResourceType?.gvr == "batch/v1/cronjobs", !store.selectedResources.isEmpty {
                    Button("Trigger CronJob…", role: .destructive) { cronJobTriggerConfirmation = true }
                        .disabled(store.isReadOnly)
                }
                if store.isSelectedResourceScalable {
                    Button("Scale…") { scalePresented = true }
                        .disabled(store.isReadOnly)
                }
                if store.isSelectedResourceRestartable {
                    Button("Restart…", role: .destructive) { restartConfirmation = true }
                        .disabled(store.isReadOnly)
                }
                if store.selectedRollbackDescription != nil {
                    Button("Roll Back to This Revision…", role: .destructive) { rollbackConfirmation = true }
                        .disabled(store.isReadOnly)
                }
                if let node = store.selectedNodeResource {
                    if node.raw?.objectValue?["spec"]?.objectValue?["unschedulable"]?.boolValue == true {
                        Button("Uncordon") { Task { await store.setSelectedNodeUnschedulable(false) } }.disabled(store.isReadOnly)
                    } else {
                        Button("Cordon…", role: .destructive) { nodeCordonConfirmation = true }.disabled(store.isReadOnly)
                    }
                    Button("Drain…") { nodeDrainPresented = true }
                        .disabled(store.isReadOnly || node.raw?.objectValue?["spec"]?.objectValue?["unschedulable"]?.boolValue != true)
                    Button("Node Shell…") { nodeShellPresented = true }
                        .disabled(store.isReadOnly)
                }
                Divider()
                Button("Check Access…") { accessCheckPresented = true }
                    .disabled(!store.connectionState.isConnected || store.selectedResourceType == nil)
                    .accessibilityIdentifier("toolbar.actions.checkAccess")
                Button("Effective RBAC…") { effectiveRBACPresented = true }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.actions.effectiveRBAC")
                Button("Pulse…") { pulsePresented = true }
                    .disabled(!store.connectionState.isConnected)
                    .accessibilityIdentifier("toolbar.actions.pulse")
                Button("Helm Releases") { Task { await store.openHelmReleases() } }
                    .disabled(!store.connectionState.isConnected)
                Button("Active Port Forwards…") { portForwardListPresented = true }
                    .disabled(!store.connectionState.isConnected)
                Button("Host SSH…") { hostSSHPresented = true }
                Toggle("Read-only Mode", isOn: Binding(get: { store.isReadOnly }, set: { store.isReadOnly = $0 }))
                    .accessibilityHint("Blocks mutating Kubernetes operations locally and in k9k-core")
                    .accessibilityIdentifier("toolbar.actions.readOnlyToggle")
                Button("Delete…", role: .destructive) { destructiveConfirmation = true }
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

struct SettingsView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var editorFile = "aliases"
    @State private var editorPresented = false
    @State private var defaultNamespace = ""
    @State private var namespaceConfirmation = false
    @State private var contextManagerPresented = false

    private var secondaryTextColor: Color {
        colorSchemeContrast == .increased ? .primary : .secondary
    }

    private var warningTextColor: Color {
        colorSchemeContrast == .increased ? .primary : .orange
    }

    private var positiveTextColor: Color {
        colorSchemeContrast == .increased ? .primary : .green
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
                    let envPath = ProcessInfo.processInfo.environment["KUBECONFIG"]
                    let nonEmptyEnvPath = (envPath?.isEmpty == false) ? envPath : nil
                    let fallbackPath = store.isDisposableOnly
                        ? (store.explicitKubeconfigPath ?? "No disposable kubeconfig selected")
                        : (nonEmptyEnvPath ?? "~/.kube/config")
                    let pathDisplay = RootDiagnosticsRedactor.redactPath(store.kubeconfigStatus?.primaryPathDisplay ?? fallbackPath)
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
                    let redactedError = RootDiagnosticsRedactor.redactText(rawError)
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
                    let selectionError = RootDiagnosticsRedactor.redactText(rawSelectionError)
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
                            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)\(context.namespace?.isEmpty == false ? " · Namespace: \(context.namespace!)" : "")")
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
                    let redactedDirectory = RootDiagnosticsRedactor.redactPath(config.directory)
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
                                ? (file.error.map(RootDiagnosticsRedactor.redactText) ?? "Loaded")
                                : "Not present"
                            HStack {
                                LabeledContent(key.capitalized, value: statusValue)
                                Spacer()
                                Button("Edit") {
                                    editorFile = key
                                    editorPresented = true
                                }
                                .accessibilityLabel("Edit K9s \(key) file")
                                .accessibilityHint("Opens the K9s \(key) configuration editor")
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
        .padding()
        .frame(minWidth: 520, idealWidth: 540)
        .sheet(isPresented: $editorPresented) { K9sConfigEditorView(name: editorFile) }
        .sheet(isPresented: $contextManagerPresented) { KubeconfigContextManagerView(isPresented: $contextManagerPresented) }
        .task(id: store.selectedContext?.id) { defaultNamespace = store.selectedContext?.namespace ?? "" }
        .confirmationDialog("Save default namespace?", isPresented: $namespaceConfirmation, titleVisibility: .visible) {
            Button("Save to Kubeconfig") { Task { _ = await store.updateActiveContextNamespace(defaultNamespace) } }
        } message: {
            Text("K9k will update the default namespace for \(store.selectedContext?.name ?? "the active context") in your kubeconfig.")
        }
    }
}

/// Defense-in-depth redaction for diagnostic text and filesystem paths shown in
/// root alerts and Settings surfaces so raw credentials, tokens, PEM private
/// keys, and host-identifying home or temporary paths are never rendered raw.
enum RootDiagnosticsRedactor {
    private static let maxDiagnosticLength = 600

    private static let textPatterns: [(pattern: String, replacement: String)] = [
        (#"(?is)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#, "<redacted-private-key>"),
        (#"(?i)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[^\r\n]*"#, "<redacted-private-key>"),
        (#"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#, "<redacted-token>"),
        (#"(?i)(authorization\s*[:=]\s*(?:bearer\s+|basic\s+)?)[^\s,;"']+"#, "$1<redacted>"),
        (#"(?i)(\bbearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1<redacted>"),
        (#"(?i)(\b(?:client-key-data|client-certificate-data|certificate-authority-data|id-token|refresh-token|access-token|client-secret|session-token|api[-_]?key|access[-_]?key|private[-_]?key|password|passwd|secret|token)\s*[:=]\s*["']?)[^\s,;"']+"#, "$1<redacted>"),
        (#"(?i)(https?://)[^/@\s]+@"#, "$1<redacted>@"),
        (#"(?i)([?&](?:token|access_token|id_token|api_key|apikey|password|secret|sig|signature|x-amz-credential|x-amz-signature)=)[^&\s]+"#, "$1<redacted>"),
    ]

    static func redactText(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = applyRedactionRules(to: trimmed)
        result = abbreviateSensitivePaths(in: result)
        if result.count > maxDiagnosticLength {
            result = String(result.prefix(maxDiagnosticLength)) + "…"
        }
        return result
    }

    static func redactPath(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let scrubbed = applyRedactionRules(to: trimmed)
        return abbreviateSensitivePaths(in: scrubbed)
    }

    private static func applyRedactionRules(to value: String) -> String {
        var result = value
        for rule in textPatterns {
            result = result.replacingOccurrences(of: rule.pattern, with: rule.replacement, options: .regularExpression)
        }
        return result
    }

    private static func abbreviateSensitivePaths(in value: String) -> String {
        var result = value
        let home = NSHomeDirectory()
        if !home.isEmpty && home != "/" {
            let normalizedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
            result = result.replacingOccurrences(of: normalizedHome + "/", with: "~/")
            if result == normalizedHome {
                result = "~"
            }
        }
        let temp = NSTemporaryDirectory()
        if !temp.isEmpty && temp != "/" {
            let normalizedTemp = temp.hasSuffix("/") ? temp : temp + "/"
            result = result.replacingOccurrences(of: normalizedTemp, with: "<temp>/")
        }
        result = result.replacingOccurrences(
            of: #"(?:/private)?/Users/[^/\s:,;"']+/"#,
            with: "~/",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?:/private)?/Users/[^/\s:,;"']+(?=$|[\s:,;"'])"#,
            with: "~",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?:/private)?/var/folders/[^/\s:,;"']+/[^/\s:,;"']+/T/"#,
            with: "<temp>/",
            options: .regularExpression
        )
        return result
    }
}
