import AppKit
import SwiftUI

struct ResourceInspectorView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    let resource: ResourceSummary?
    let type: ResourceType?
    let events: [ClusterEvent]
    let isPresented: Bool
    let presentationGeneration: Int
    @Binding var section: InspectorSection
    @State private var isLoadingEvents = false
    @State private var eventsReloadNonce = 0
    @State private var overviewDetailsResourceID: ResourceSummary.ID?
    @State private var overviewPreparationTask: Task<Void, Never>?
    @State private var handledPresentationGeneration = 0
    @State private var contextManagerPresented = false
    @State private var didCopyJSON = false
    @State private var copiedJSONTask: Task<Void, Never>?

    /// The raw-object viewer can be revisited many times while a watch is
    /// updating the resource list. Keep the expensive JSON serialization out
    /// of those unrelated observer passes, while still invalidating it for a
    /// new Kubernetes resource version.
    private static let rawJSONCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 24
        return cache
    }()

    enum InspectorSection: String, CaseIterable, Identifiable { case overview = "Overview", events = "Events", raw = "Raw JSON", metadata = "Metadata"; var id: String { rawValue } }

    var body: some View {
        Group {
            if let resource {
                VStack(spacing: 0) {
                    inspectorHeader(resource)
                    Divider()
                    Picker("Inspector section", selection: $section) { ForEach(InspectorSection.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help("Switch inspector section (⌘1 Overview, ⌘2 Events, ⌘3 Raw JSON, ⌘4 Metadata)")
                        .accessibilityLabel("Inspector section")
                        .accessibilityHint("Use Command-1 through Command-4 to switch sections")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    Divider()
                    Group {
                        switch section {
                        case .overview:
                            overview(resource)
                        case .events:
                            eventList
                        case .raw:
                            rawJSON(resource)
                        case .metadata:
                            metadata(resource)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .navigationTitle(resource.name)
            } else {
                ContentUnavailableView(
                    "No Selection",
                    systemImage: "sidebar.right",
                    description: Text("Select a \(type?.kind ?? "resource") to inspect its status, metadata, and raw Kubernetes object.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Keep dense inspector content flat and opaque rather than letting
        // translucent backing material reduce contrast on grouped forms,
        // events, or syntax-highlighted JSON (K9K-UI-026).
        .background(WindowBackgroundShapeStyle.windowBackground)
        .task(id: "\(store.selectedContext?.id ?? "")-\(isPresented)-\(resource?.id ?? "")-\(section.rawValue)-\(eventsReloadNonce)") {
            // Event polling is valuable while reading the timeline but wastes
            // API capacity (and triggers needless view updates) on Overview,
            // Raw JSON, and Metadata. Including context ID and reload nonce
            // guarantees context switches cancel polling immediately and Retry
            // restarts the single structured loop cleanly.
            guard isPresented, section == .events, let resource else {
                isLoadingEvents = false
                return
            }
            isLoadingEvents = true
            var keepPolling = await store.loadEvents(for: resource)
            guard !Task.isCancelled else { return }
            isLoadingEvents = false
            while keepPolling && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                keepPolling = await store.loadEvents(for: resource)
            }
        }
        .onChange(of: resource?.id, initial: true) { _, resourceID in
            copiedJSONTask?.cancel()
            copiedJSONTask = nil
            didCopyJSON = false
            prepareOverviewForSelection(resourceID)
        }
        .onChange(of: presentationGeneration, initial: true) { _, generation in
            handleInspectorReveal(generation: generation)
        }
        .onChange(of: isPresented) { _, isPresented in
            guard !isPresented else { return }
            overviewPreparationTask?.cancel()
            overviewPreparationTask = nil
        }
        .onChange(of: accessibilityReduceMotion) { _, reduceMotion in
            guard reduceMotion, isPresented, let resourceID = resource?.id else { return }
            overviewPreparationTask?.cancel()
            overviewPreparationTask = nil
            setOverviewDetailsResourceID(resourceID)
            handledPresentationGeneration = presentationGeneration
        }
        .onDisappear {
            overviewPreparationTask?.cancel()
            overviewPreparationTask = nil
            copiedJSONTask?.cancel()
            copiedJSONTask = nil
            didCopyJSON = false
        }
        .sheet(isPresented: $contextManagerPresented) {
            KubeconfigContextManagerView(isPresented: $contextManagerPresented)
        }
    }

    private var switchContextAction: (() -> Void)? {
        store.contexts.count > 1 ? { contextManagerPresented = true } : nil
    }

    private func chooseKubeconfig() {
        if let path = KubeconfigFilePicker.chooseFile() {
            Task { await store.reloadKubeconfig(path: path) }
        }
    }

    private func retryHydration(for diagnostic: OperationalDiagnostic) {
        Task {
            if diagnostic.category == .unauthorized {
                await store.reloadKubeconfig()
                guard store.connectionState == .ready else { return }
            }
            await store.retrySelectedResourceHydration()
        }
    }

    private func inspectorHeader(_ resource: ResourceSummary) -> some View {
        let subtitle = resource.namespace?.isEmpty == false ? "\(resource.kind) · \(resource.namespace!)" : resource.kind
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol(for: resource.kind))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(resource.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(resource.name)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(subtitle)
                    Spacer(minLength: 8)
                    statusIndicator(resource.status, font: .caption.weight(.medium))
                        .frame(maxWidth: 140, alignment: .trailing)
                        .layoutPriority(1)
                        .help(resource.status)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(resource.kind) \(resource.name), \(resource.namespace?.isEmpty == false ? "namespace \(resource.namespace!)" : "cluster-scoped"), status \(resource.status)")
    }

    @ViewBuilder private var eventList: some View {
        if isLoadingEvents && events.isEmpty && store.eventsDiagnostic == nil {
            ProgressView("Loading events…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Loading Kubernetes events")
        } else if let diagnostic = store.eventsDiagnostic {
            PermissionRecoveryEmptyView(
                diagnostic: diagnostic,
                onSwitchContext: switchContextAction,
                onChooseKubeconfig: chooseKubeconfig,
                onCheckAccess: { store.openAccessCheck(prefill: $0) },
                onRetry: {
                    if diagnostic.category == .unauthorized {
                        Task {
                            await store.reloadKubeconfig()
                            if store.connectionState == .ready {
                                eventsReloadNonce &+= 1
                            }
                        }
                    } else {
                        eventsReloadNonce &+= 1
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if events.isEmpty {
            ContentUnavailableView(
                "No Events",
                systemImage: "bell.slash",
                description: Text("There are no Kubernetes events for this resource.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(events) { event in
                        let isWarning = event.type == "Warning"
                        let footerParts = eventFooterParts(for: event)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Label(event.type, systemImage: isWarning ? "exclamationmark.triangle.fill" : "info.circle")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isWarning ? Color.orange : Color.secondary)
                                    .fixedSize()
                                Text(event.reason)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(event.reason)
                                Spacer(minLength: 6)
                                Text(event.lastSeen.formatted(date: .omitted, time: .shortened))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            Text(event.message)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            if !footerParts.isEmpty {
                                Text(footerParts.joined(separator: " · "))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder private func overview(_ resource: ResourceSummary) -> some View {
        Form {
            resourceSummary(resource)
            if let hydrationDiagnostic = store.selectedResourceHydrationDiagnostic, resource.raw == nil {
                Section("Object Details") {
                    let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: hydrationDiagnostic)
                    Label(hydrationDiagnostic.title, systemImage: hydrationDiagnostic.category == .forbidden ? "hand.raised.fill" : "exclamationmark.triangle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    if !guidance.isEmpty {
                        Text(guidance)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        Button("Retry Details") { retryHydration(for: hydrationDiagnostic) }
                        if let prefill = hydrationDiagnostic.accessCheckPrefill {
                            Button("Check Access…") { store.openAccessCheck(prefill: prefill) }
                        }
                        if hydrationDiagnostic.canSwitchContext, let switchContextAction {
                            Button("Switch Context…", action: switchContextAction)
                        }
                        if hydrationDiagnostic.canChooseKubeconfig {
                            Button("Choose Kubeconfig…", action: chooseKubeconfig)
                        }
                    }
                    .controlSize(.small)
                    DiagnosticTechnicalDetailsDisclosure(diagnostic: hydrationDiagnostic)
                }
            } else if resource.raw == nil && store.isHydratingSelectedResource {
                Section("Object Details") {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading full object details…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if overviewDetailsResourceID == resource.id {
                schemaFreeDetails(resource, type: type)
                if let access = store.deleteAccess {
                    Section("Access") {
                        LabeledContent("Delete") {
                            Label(
                                access.allowed ? "Allowed" : "Not allowed",
                                systemImage: access.allowed ? "checkmark.circle" : "lock.fill"
                            )
                            .font(.callout.weight(.medium))
                            .foregroundStyle(access.allowed ? Color.primary : Color.secondary)
                        }
                        if let reason = access.reason, !reason.isEmpty {
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let type {
                            Button("Check Access…") {
                                store.openAccessCheck(prefill: AccessCheckPrefill(
                                    gvr: type.gvr, verb: "delete",
                                    namespace: type.namespaced ? (resource.namespace ?? "") : "",
                                    name: resource.name, subresource: "",
                                    summary: "Check delete access for \(type.kind) \(resource.name)"
                                ))
                            }
                            .controlSize(.small)
                        }
                    }
                } else if store.isCheckingDeleteAccess {
                    Section("Access") { LabeledContent("Delete") { ProgressView().controlSize(.small) } }
                }
                metrics(resource)
                podDetails(resource)
                serviceDetails(resource)
                nodeDetails(resource)
                configurationDetails(resource)
                rolloutDetails(resource)
                if let type, ["deployments", "statefulsets", "daemonsets", "replicasets"].contains(type.resource), resource.namespace?.isEmpty == false {
                    RolloutHistorySection(resource: resource, type: type)
                }
                rbacDetails(resource)
                if resource.labels?["owner"] == "helm", let release = helmReleaseName(resource), let namespace = resource.namespace, !namespace.isEmpty {
                    HelmReleaseHistorySection(release: release, namespace: namespace)
                }
                if let labels = resource.labels, !labels.isEmpty {
                    Section("Labels") {
                        ForEach(labels.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                            metadataEntryRow(key: key, value: value)
                        }
                    }
                }
            } else {
                Section("Details") {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing resource details…")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Preparing resource details")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private func resourceSummary(_ resource: ResourceSummary) -> some View {
        Section("Resource") {
            detailRow("Kind", value: resource.kind)
            detailRow("Name", value: resource.name)
            detailRow("Namespace", value: resource.namespace ?? "Cluster-scoped")
            LabeledContent("Status") {
                statusIndicator(resource.status, font: .callout.weight(.medium))
            }
            detailRow("Age", value: resource.age, monospacedDigits: true)
        }
    }

    private func detailRow(
        _ label: String,
        value: String,
        monospaced: Bool = false,
        monospacedDigits: Bool = false
    ) -> some View {
        LabeledContent(label) {
            Group {
                if monospaced {
                    Text(value).font(.callout.monospaced())
                } else if monospacedDigits {
                    Text(value).monospacedDigit()
                } else {
                    Text(value)
                }
            }
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    /// Presents Kubernetes label/annotation pairs in a vertical stack so long
    /// DNS-prefixed keys and values never collide or clip at 340–420pt widths.
    private func metadataEntryRow(key: String, value: String, collapseLongValue: Bool = false) -> some View {
        let isLongBlob = collapseLongValue && value.count > 280
        return VStack(alignment: .leading, spacing: 2) {
            Text(key)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if isLongBlob {
                Text(value)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(6)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                Text("Full value available in Raw JSON (⌘3)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(value)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(key): \(value)")
    }

    private func statusIndicator(_ status: String, font: Font) -> some View {
        HStack(spacing: 4) {
            if let symbol = statusSymbol(for: status) {
                Image(systemName: symbol)
                    .font(.caption2)
                    .accessibilityHidden(true)
            }
            Text(status)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(font)
        .foregroundStyle(statusColor(status))
    }

    private func setOverviewDetailsResourceID(_ value: ResourceSummary.ID?) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            overviewDetailsResourceID = value
        }
    }

    /// Row selection while the inspector is already visible should feel
    /// instantaneous. If selection changes while it is hidden, avoid building
    /// an off-screen Form; the actual reveal path below will prepare it.
    private func prepareOverviewForSelection(_ resourceID: ResourceSummary.ID?) {
        overviewPreparationTask?.cancel()
        overviewPreparationTask = nil
        guard let resourceID else {
            setOverviewDetailsResourceID(nil)
            return
        }
        if isPresented {
            if handledPresentationGeneration < presentationGeneration {
                // A row can change during the short reveal handoff. Replace
                // the cancelled preparation with one for the new resource so
                // the inspector cannot remain on its Preparing state.
                handleInspectorReveal(generation: presentationGeneration)
            } else {
                setOverviewDetailsResourceID(resourceID)
            }
        } else if overviewDetailsResourceID != resourceID {
            setOverviewDetailsResourceID(nil)
        }
    }

    /// Defer the large detail tree only for a real hidden-to-visible system
    /// inspector transition. A prepared resource survives hide/reveal, and
    /// Reduce Motion skips the delay because the system transition is reduced.
    private func handleInspectorReveal(generation: Int) {
        overviewPreparationTask?.cancel()
        overviewPreparationTask = nil
        guard generation > handledPresentationGeneration, isPresented else { return }
        guard let resourceID = resource?.id else {
            // Revealing an empty inspector completes the handoff. A later
            // selection occurs in an already-visible surface and should
            // prepare immediately rather than inheriting a stale generation.
            handledPresentationGeneration = generation
            return
        }

        guard overviewDetailsResourceID != resourceID else {
            handledPresentationGeneration = generation
            return
        }

        guard !accessibilityReduceMotion else {
            setOverviewDetailsResourceID(resourceID)
            handledPresentationGeneration = generation
            return
        }

        overviewPreparationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled,
                  self.isPresented,
                  self.presentationGeneration == generation,
                  self.resource?.id == resourceID else { return }
            setOverviewDetailsResourceID(resourceID)
            handledPresentationGeneration = generation
            overviewPreparationTask = nil
        }
    }

    @ViewBuilder private func metrics(_ resource: ResourceSummary) -> some View {
        if let metrics = store.resourceMetrics, metrics.name == resource.name, metrics.namespace == resource.namespace {
            Section("Metrics") {
                detailRow("CPU", value: metrics.usage["cpu"] ?? "—", monospacedDigits: true)
                detailRow("Memory", value: metrics.usage["memory"] ?? "—", monospacedDigits: true)
                detailRow("Sample", value: metrics.timestamp.formatted(date: .omitted, time: .standard), monospacedDigits: true)
                if !metrics.window.isEmpty { detailRow("Window", value: metrics.window, monospacedDigits: true) }
                if !metrics.containers.isEmpty {
                    ForEach(metrics.containers) { container in
                        detailRow(
                            container.name,
                            value: "CPU \(container.usage["cpu"] ?? "—") · Memory \(container.usage["memory"] ?? "—")",
                            monospacedDigits: true
                        )
                    }
                }
                WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    Button("Open in Pulse…") { store.openPulseDrilldown(for: resource) }
                        .accessibilityHint("Shows this \(resource.kind)'s metrics in the bounded cluster Pulse view")
                    Button("Refresh Usage") { Task { await store.loadMetrics(for: resource) } }
                }
                .controlSize(.small)
            }
        } else if store.isLoadingMetrics, resource.kind == "Pod" || resource.kind == "Node" {
            Section("Metrics") { LabeledContent("Usage") { ProgressView().controlSize(.small) } }
        } else if let diagnostic = store.metricsDiagnostic, resource.kind == "Pod" || resource.kind == "Node" {
            Section("Metrics") {
                let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
                LabeledContent("Usage", value: diagnostic.category == .forbidden ? "Permission Denied" : "Unavailable")
                if !guidance.isEmpty {
                    Text(guidance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    Button("Retry Metrics") { Task { await store.loadMetrics(for: resource) } }
                    if let prefill = diagnostic.accessCheckPrefill {
                        Button("Check Metrics Access…") { store.openAccessCheck(prefill: prefill) }
                    }
                    Button("Open Pulse Diagnostics…") { store.openPulseDrilldown(for: resource) }
                }
                .controlSize(.small)
                DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
            }
        } else if let message = store.metricsUnavailableMessage, resource.kind == "Pod" || resource.kind == "Node" {
            Section("Metrics") {
                LabeledContent("Usage", value: "Unavailable")
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    Button("Retry Metrics") { Task { await store.loadMetrics(for: resource) } }
                    Button("Open Pulse Diagnostics…") { store.openPulseDrilldown(for: resource) }
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder private func schemaFreeDetails(_ resource: ResourceSummary, type: ResourceType?) -> some View {
        // Avoid duplicating the dedicated Pod/Service/Node/workload/RBAC
        // inspectors. Everything else, including arbitrary CRDs, is rendered
        // only from structural Kubernetes conventions rather than a guessed
        // OpenAPI schema or custom resource fields.
        let specialisedKinds: Set<String> = ["Pod", "Service", "Node", "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "ReplicationController", "Job", "CronJob", "ConfigMap", "Secret", "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding", "ServiceAccount"]
        if !specialisedKinds.contains(resource.kind), let raw = resource.raw?.objectValue {
        let metadata = raw["metadata"]?.objectValue ?? [:]
        let spec = raw["spec"]?.objectValue ?? [:]
        let status = raw["status"]?.objectValue ?? [:]
        Section("Resource Identity") {
            if let type { detailRow("Resource", value: type.gvr, monospaced: true) }
            detailRow("API Version", value: resource.apiVersion)
            detailRow("Scope", value: resource.namespace?.isEmpty == false ? "Namespaced" : "Cluster-scoped")
            if let generation = metadata["generation"]?.intValue { detailRow("Generation", value: "\(generation)", monospacedDigits: true) }
            if let observed = status["observedGeneration"]?.intValue { detailRow("Observed generation", value: "\(observed)", monospacedDigits: true) }
            if !spec.isEmpty { detailRow("Spec fields", value: "\(spec.count)", monospacedDigits: true) }
            if !status.isEmpty { detailRow("Status fields", value: "\(status.count)", monospacedDigits: true) }
        }
        let conditions = status["conditions"]?.arrayValue ?? []
        if !conditions.isEmpty {
            Section("Conditions") {
                ForEach(Array(conditions.enumerated()), id: \.offset) { _, condition in
                    if let value = condition.objectValue, let conditionType = value["type"]?.stringValue {
                        VStack(alignment: .leading, spacing: 2) {
                            LabeledContent(conditionType, value: value["status"]?.stringValue ?? "Unknown")
                            if let reason = value["reason"]?.stringValue, !reason.isEmpty {
                                Text(reason)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let message = value["message"]?.stringValue, !message.isEmpty {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            if let transition = value["lastTransitionTime"]?.stringValue, !transition.isEmpty {
                                Text("Last transition: \(transition)")
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
        }
    }

    @ViewBuilder private func podDetails(_ resource: ResourceSummary) -> some View {
        if resource.kind == "Pod", let raw = resource.raw?.objectValue {
        let spec = raw["spec"]?.objectValue ?? [:]
        let status = raw["status"]?.objectValue ?? [:]
        Section("Pod") {
            if let node = spec["nodeName"]?.stringValue { detailRow("Node", value: node) }
            if let serviceAccount = spec["serviceAccountName"]?.stringValue { detailRow("Service account", value: serviceAccount) }
            if let podIP = status["podIP"]?.stringValue { detailRow("Pod IP", value: podIP, monospaced: true) }
            if let hostIP = status["hostIP"]?.stringValue { detailRow("Host IP", value: hostIP, monospaced: true) }
            if let qos = status["qosClass"]?.stringValue { detailRow("QoS class", value: qos) }
            if let policy = spec["restartPolicy"]?.stringValue { detailRow("Restart policy", value: policy) }
        }
        let statuses = status["containerStatuses"]?.arrayValue ?? []
        let initStatuses = status["initContainerStatuses"]?.arrayValue ?? []
        let containers = spec["containers"]?.arrayValue ?? []
        if !containers.isEmpty || !initStatuses.isEmpty {
            Section("Containers") {
                ForEach(Array(containers.enumerated()), id: \.offset) { _, container in
                    if let value = container.objectValue {
                        let name = value["name"]?.stringValue ?? "Container"
                        let runtime = statuses.first { $0.objectValue?["name"]?.stringValue == name }?.objectValue
                        let restarts = runtime?["restartCount"]?.intValue
                        let state = containerState(runtime)
                        let hasUnhealthyState = state != nil && state != "Running"
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(name)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(name)
                                Spacer(minLength: 6)
                                if let ready = runtime?["ready"]?.boolValue {
                                    Label(ready ? "Ready" : "Not ready", systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(ready ? .green : .orange)
                                        .fixedSize()
                                }
                            }
                            Text(value["image"]?.stringValue ?? "—")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            if let restarts {
                                let restartLabel = restarts == 1 ? "1 restart" : "\(restarts) restarts"
                                if !hasUnhealthyState, let state {
                                    Text("\(state) · \(restartLabel)")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(restarts > 0 ? Color.orange : Color.secondary)
                                } else {
                                    Text("Restarts: \(restarts)")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(restarts > 0 ? Color.orange : Color.secondary)
                                }
                            } else if !hasUnhealthyState, let state {
                                Text(state)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if hasUnhealthyState, let state {
                                Text(state)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                if !initStatuses.isEmpty {
                    Divider()
                    Text("Init containers")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(Array(initStatuses.enumerated()), id: \.offset) { _, container in
                        if let value = container.objectValue {
                            detailRow(
                                value["name"]?.stringValue ?? "Init container",
                                value: containerState(value) ?? "Completed status unavailable"
                            )
                        }
                    }
                }
            }
        }
        let conditions = status["conditions"]?.arrayValue ?? []
        if !conditions.isEmpty {
            Section("Conditions") {
                ForEach(Array(conditions.enumerated()), id: \.offset) { _, condition in
                    if let value = condition.objectValue, let type = value["type"]?.stringValue {
                        let conditionStatus = value["status"]?.stringValue ?? "Unknown"
                        let reason = value["reason"]?.stringValue ?? ""
                        let message = value["message"]?.stringValue ?? ""
                        VStack(alignment: .leading, spacing: 2) {
                            LabeledContent(type, value: conditionStatus)
                            if !reason.isEmpty {
                                Text(reason)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !message.isEmpty {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
        }
    }

    @ViewBuilder private func serviceDetails(_ resource: ResourceSummary) -> some View {
        if resource.kind == "Service", let raw = resource.raw?.objectValue {
        let spec = raw["spec"]?.objectValue ?? [:]
        let status = raw["status"]?.objectValue ?? [:]
        Section("Service") {
            detailRow("Type", value: spec["type"]?.stringValue ?? "ClusterIP")
            if let clusterIP = spec["clusterIP"]?.stringValue { detailRow("Cluster IP", value: clusterIP, monospaced: true) }
            let clusterIPs = spec["clusterIPs"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if clusterIPs.count > 1 { detailRow("Cluster IPs", value: clusterIPs.joined(separator: ", "), monospaced: true) }
            if let external = spec["externalName"]?.stringValue, !external.isEmpty { detailRow("External name", value: external) }
            if let affinity = spec["sessionAffinity"]?.stringValue { detailRow("Session affinity", value: affinity) }
            let selector = spec["selector"]?.objectValue ?? [:]
            if !selector.isEmpty { detailRow("Selector", value: selector.keys.sorted().map { "\($0)=\(selector[$0]?.stringValue ?? "")" }.joined(separator: ", ")) }
        }
        let ports = spec["ports"]?.arrayValue ?? []
        if !ports.isEmpty {
            Section("Ports") {
                ForEach(Array(ports.enumerated()), id: \.offset) { _, port in
                    if let value = port.objectValue {
                        let name = value["name"]?.stringValue
                        let number = value["port"]?.intValue.map(String.init) ?? "—"
                        let target = scalar(value["targetPort"]) ?? number
                        let nodePort = value["nodePort"]?.intValue.map { " · node \($0)" } ?? ""
                        detailRow(
                            name ?? "Port \(number)",
                            value: "\(value["protocol"]?.stringValue ?? "TCP") \(number) → \(target)\(nodePort)",
                            monospacedDigits: true
                        )
                    }
                }
            }
        }
        let ingress = status["loadBalancer"]?.objectValue?["ingress"]?.arrayValue ?? []
        let endpoints = ingress.compactMap { $0.objectValue?["ip"]?.stringValue ?? $0.objectValue?["hostname"]?.stringValue }
        if !endpoints.isEmpty { Section("Load Balancer") { detailRow("Ingress", value: endpoints.joined(separator: ", "), monospaced: true) } }
        }
    }

    @ViewBuilder private func nodeDetails(_ resource: ResourceSummary) -> some View {
        if resource.kind == "Node", let raw = resource.raw?.objectValue {
        let spec = raw["spec"]?.objectValue ?? [:]
        let status = raw["status"]?.objectValue ?? [:]
        Section("Scheduling") {
            detailRow("Scheduling", value: spec["unschedulable"]?.boolValue == true ? "Cordoned" : "Schedulable")
            if let podCIDR = spec["podCIDR"]?.stringValue, !podCIDR.isEmpty { detailRow("Pod CIDR", value: podCIDR, monospaced: true) }
            let taints = spec["taints"]?.arrayValue ?? []
            if !taints.isEmpty { detailRow("Taints", value: taints.compactMap { taintSummary($0.objectValue) }.joined(separator: ", ")) }
        }
        let addresses = status["addresses"]?.arrayValue ?? []
        if !addresses.isEmpty {
            Section("Addresses") {
                ForEach(Array(addresses.enumerated()), id: \.offset) { _, address in
                    if let value = address.objectValue {
                        detailRow(value["type"]?.stringValue ?? "Address", value: value["address"]?.stringValue ?? "—", monospaced: true)
                    }
                }
            }
        }
        let info = status["nodeInfo"]?.objectValue ?? [:]
        if !info.isEmpty {
            Section("System") {
                if let version = info["kubeletVersion"]?.stringValue { detailRow("Kubelet", value: version, monospacedDigits: true) }
                if let runtime = info["containerRuntimeVersion"]?.stringValue { detailRow("Container runtime", value: runtime) }
                if let os = info["osImage"]?.stringValue { detailRow("OS image", value: os) }
                if let kernel = info["kernelVersion"]?.stringValue { detailRow("Kernel", value: kernel, monospacedDigits: true) }
                if let architecture = info["architecture"]?.stringValue { detailRow("Architecture", value: architecture) }
            }
        }
        let conditions = status["conditions"]?.arrayValue ?? []
        if !conditions.isEmpty {
            Section("Conditions") {
                ForEach(Array(conditions.enumerated()), id: \.offset) { _, condition in
                    if let value = condition.objectValue, let type = value["type"]?.stringValue {
                        let conditionStatus = value["status"]?.stringValue ?? "Unknown"
                        let isHealthyCondition = (type == "Ready" && conditionStatus == "True") || (type != "Ready" && conditionStatus == "False")
                        let message = value["message"]?.stringValue ?? ""
                        VStack(alignment: .leading, spacing: 2) {
                            LabeledContent(type, value: conditionStatus)
                            if !isHealthyCondition, !message.isEmpty {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
        }
    }

    @ViewBuilder private func configurationDetails(_ resource: ResourceSummary) -> some View {
        if ["ConfigMap", "Secret"].contains(resource.kind), let raw = resource.raw?.objectValue {
        let data = raw["data"]?.objectValue ?? [:]
        let binaryData = raw["binaryData"]?.objectValue ?? [:]
        if resource.kind == "ConfigMap" {
            Section("ConfigMap Data") {
                detailRow("Entries", value: "\(data.count + binaryData.count)", monospacedDigits: true)
                if raw["immutable"]?.boolValue == true { detailRow("Immutable", value: "Yes") }
                ForEach(Array(data.keys.sorted().prefix(100)), id: \.self) { key in
                    detailRow(key, value: "\(data[key]?.stringValue?.count ?? 0) characters", monospacedDigits: true)
                }
                if data.count > 100 { Text("Showing the first 100 keys.").font(.caption).foregroundStyle(.secondary) }
            }
        } else {
            Section("Secret") {
                detailRow("Type", value: raw["type"]?.stringValue ?? "Opaque")
                detailRow("Data keys", value: "\(data.count + binaryData.count)", monospacedDigits: true)
                if raw["immutable"]?.boolValue == true { detailRow("Immutable", value: "Yes") }
                // Never decode or display Secret values here. The key names and
                // encoded lengths are useful operationally without widening
                // accidental disclosure in the normal inspector overview.
                ForEach(Array(data.keys.sorted().prefix(100)), id: \.self) { key in
                    detailRow(key, value: "\(data[key]?.stringValue?.count ?? 0) encoded characters", monospacedDigits: true)
                }
                if data.count > 100 { Text("Showing the first 100 keys.").font(.caption).foregroundStyle(.secondary) }
            }
        }
        }
    }

    @ViewBuilder private func rbacDetails(_ resource: ResourceSummary) -> some View {
        if let raw = resource.raw?.objectValue {
            switch resource.kind {
        case "Role", "ClusterRole":
            let rules = raw["rules"]?.arrayValue ?? []
            if rules.isEmpty {
                Section("RBAC Rules") { Text("This role has no rules.").foregroundStyle(.secondary) }
            } else {
                Section("RBAC Rules") {
                    ForEach(Array(rules.enumerated()), id: \.offset) { index, rule in
                        if let object = rule.objectValue {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(ruleSummary(object))
                                    .font(.callout.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("API groups: \(list(object["apiGroups"], fallback: "core"))")
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Resources: \(list(object["resources"], fallback: "non-resource URL"))")
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let names = object["resourceNames"], !list(names).isEmpty {
                                    Text("Names: \(list(names))")
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .font(.caption)
                            .textSelection(.enabled)
                            if index < rules.count - 1 { Divider() }
                        }
                    }
                }
            }
        case "RoleBinding", "ClusterRoleBinding":
            Section("Role Reference") {
                let roleRef = raw["roleRef"]?.objectValue ?? [:]
                detailRow("Kind", value: roleRef["kind"]?.stringValue ?? "—")
                detailRow("Name", value: roleRef["name"]?.stringValue ?? "—")
                detailRow("API group", value: roleRef["apiGroup"]?.stringValue ?? "rbac.authorization.k8s.io")
            }
            let subjects = raw["subjects"]?.arrayValue ?? []
            Section("Subjects") {
                if subjects.isEmpty {
                    Text("No subjects are bound.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(subjects.enumerated()), id: \.offset) { _, subject in
                        if let object = subject.objectValue {
                            let subjectKind = object["kind"]?.stringValue ?? "Subject"
                            let subjectName = object["name"]?.stringValue ?? "—"
                            let subjectNamespace = object["namespace"]?.stringValue
                            VStack(alignment: .leading, spacing: 2) {
                                Text(subjectName)
                                    .font(.callout.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(subjectNamespace?.isEmpty == false ? "\(subjectKind) · \(subjectNamespace!)" : subjectKind)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
            }
        case "ServiceAccount":
            Section("Service Account") {
                detailRow("Automount token", value: raw["automountServiceAccountToken"]?.boolValue == false ? "Disabled" : "Default")
                let pullSecrets = raw["imagePullSecrets"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue } ?? []
                if !pullSecrets.isEmpty { detailRow("Image pull secrets", value: pullSecrets.joined(separator: ", ")) }
            }
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func rolloutDetails(_ resource: ResourceSummary) -> some View {
        if ["Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "ReplicationController"].contains(resource.kind),
           let object = resource.raw?.objectValue,
           let status = object["status"]?.objectValue {
        let desired = object["spec"]?.objectValue?["replicas"]?.intValue
        let ready = status["readyReplicas"]?.intValue ?? 0
        let updated = status["updatedReplicas"]?.intValue ?? 0
        let available = status["availableReplicas"]?.intValue ?? 0
        let unavailable = status["unavailableReplicas"]?.intValue ?? 0
        let desiredNodes = status["desiredNumberScheduled"]?.intValue ?? 0
        let daemonSetHealthy = desiredNodes > 0 && (status["numberAvailable"]?.intValue ?? 0) >= desiredNodes && (status["updatedNumberScheduled"]?.intValue ?? 0) >= desiredNodes
        let replicaWorkloadHealthy = desired != nil && desired == ready && desired == updated && unavailable == 0
        let isComplete = resource.kind == "DaemonSet" ? daemonSetHealthy : replicaWorkloadHealthy
        Section("Rollout") {
            HStack {
                Label(isComplete ? "Healthy" : "Progressing", systemImage: isComplete ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(isComplete ? .green : .orange)
                    .fontWeight(.medium)
                Spacer()
                if let desired {
                    Text("Desired \(desired)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            if resource.kind == "DaemonSet" {
                detailRow("Scheduled", value: "\(status["currentNumberScheduled"]?.intValue ?? 0) current · \(status["desiredNumberScheduled"]?.intValue ?? 0) desired", monospacedDigits: true)
                detailRow("Updated", value: "\(status["updatedNumberScheduled"]?.intValue ?? 0)", monospacedDigits: true)
                detailRow("Available", value: "\(status["numberAvailable"]?.intValue ?? 0)", monospacedDigits: true)
            } else {
                detailRow("Ready", value: "\(ready)", monospacedDigits: true)
                detailRow("Updated", value: "\(updated)", monospacedDigits: true)
                detailRow("Available", value: "\(available)", monospacedDigits: true)
                if unavailable > 0 { detailRow("Unavailable", value: "\(unavailable)", monospacedDigits: true) }
            }
            if let revision = status["currentRevision"]?.stringValue { detailRow("Current revision", value: revision, monospaced: true) }
            if let revision = status["updateRevision"]?.stringValue, revision != status["currentRevision"]?.stringValue { detailRow("Update revision", value: revision, monospaced: true) }
            let conditions = status["conditions"]?.arrayValue ?? []
            ForEach(Array(conditions.enumerated()), id: \.offset) { _, condition in
                if let value = condition.objectValue,
                   let type = value["type"]?.stringValue,
                   let conditionStatus = value["status"]?.stringValue {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(type): \(conditionStatus)")
                            .font(.caption.weight(.medium))
                        if let reason = value["reason"]?.stringValue, !reason.isEmpty {
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let message = value["message"]?.stringValue, !message.isEmpty {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        }
    }

    @ViewBuilder private func metadata(_ resource: ResourceSummary) -> some View {
        Form {
            Section("Identity") {
                detailRow("Kind", value: resource.kind)
                detailRow("Name", value: resource.name)
                detailRow("Namespace", value: resource.namespace ?? "Cluster-scoped")
                detailRow("UID", value: resource.uid, monospaced: true)
                if let resourceVersion = resource.resourceVersion, !resourceVersion.isEmpty {
                    detailRow("Resource version", value: resourceVersion, monospaced: true)
                }
                detailRow("API Version", value: resource.apiVersion)
            }
            Section("Lifecycle") {
                detailRow("Created", value: resource.createdAt.formatted(date: .abbreviated, time: .shortened), monospacedDigits: true)
                detailRow("Age", value: resource.age, monospacedDigits: true)
            }
            if let hydrationDiagnostic = store.selectedResourceHydrationDiagnostic, resource.raw == nil {
                Section("Annotations & Owners") {
                    let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: hydrationDiagnostic)
                    Label(hydrationDiagnostic.title, systemImage: hydrationDiagnostic.category == .forbidden ? "hand.raised.fill" : "exclamationmark.triangle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    if !guidance.isEmpty {
                        Text(guidance)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        Button("Retry Details") { retryHydration(for: hydrationDiagnostic) }
                        if let prefill = hydrationDiagnostic.accessCheckPrefill {
                            Button("Check Access…") { store.openAccessCheck(prefill: prefill) }
                        }
                        if hydrationDiagnostic.canSwitchContext, let switchContextAction {
                            Button("Switch Context…", action: switchContextAction)
                        }
                        if hydrationDiagnostic.canChooseKubeconfig {
                            Button("Choose Kubeconfig…", action: chooseKubeconfig)
                        }
                    }
                    .controlSize(.small)
                    DiagnosticTechnicalDetailsDisclosure(diagnostic: hydrationDiagnostic)
                }
            } else if resource.raw == nil && store.isHydratingSelectedResource {
                Section("Annotations & Owners") {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading full object metadata…")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let metadata = resource.raw?.objectValue?["metadata"]?.objectValue {
                let annotations = metadata["annotations"]?.objectValue ?? [:]
                if !annotations.isEmpty {
                    Section("Annotations") {
                        ForEach(annotations.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                            metadataEntryRow(key: key, value: value.stringValue ?? "—", collapseLongValue: true)
                        }
                    }
                }
                let owners = metadata["ownerReferences"]?.arrayValue ?? []
                if !owners.isEmpty {
                    Section("Owners") {
                        ForEach(Array(owners.enumerated()), id: \.offset) { _, owner in
                            if let value = owner.objectValue {
                                detailRow(value["kind"]?.stringValue ?? "Owner", value: value["name"]?.stringValue ?? "—")
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private func rawJSON(_ resource: ResourceSummary) -> some View {
        if resource.raw == nil, store.isHydratingSelectedResource {
            ProgressView("Loading full Kubernetes object…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if resource.raw == nil, let diagnostic = store.selectedResourceHydrationDiagnostic {
            PermissionRecoveryEmptyView(
                diagnostic: diagnostic,
                onSwitchContext: switchContextAction,
                onChooseKubeconfig: chooseKubeconfig,
                onCheckAccess: { store.openAccessCheck(prefill: $0) },
                onRetry: { retryHydration(for: diagnostic) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            let source = prettyJSON(resource)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Sorted, API-faithful object JSON")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Button {
                        copyJSON(source)
                    } label: {
                        if didCopyJSON {
                            Label("Copied", systemImage: "checkmark")
                        } else {
                            Text("Copy JSON")
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(resource.raw == nil)
                    .help("Copy the full Kubernetes object as sorted JSON")
                    .accessibilityLabel("Copy JSON")
                    .accessibilityHint("Copies the full Kubernetes object as sorted JSON")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                Divider()
                SyntaxHighlightedTextView(source: source, language: .json)
                    .accessibilityLabel("Raw JSON for \(resource.kind) \(resource.name)")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func copyJSON(_ source: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
        didCopyJSON = true
        copiedJSONTask?.cancel()
        copiedJSONTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopyJSON = false
            copiedJSONTask = nil
        }
    }

    private func prettyJSON(_ resource: ResourceSummary) -> String {
        let contextKey = store.selectedContext?.id ?? ""
        let cacheKey = "\(contextKey)|\(resource.id)|\(resource.resourceVersion ?? "")|\(resource.raw == nil ? "summary" : "raw")" as NSString
        if let cached = Self.rawJSONCache.object(forKey: cacheKey) {
            return cached as String
        }
        let raw = resource.raw
        guard let raw, let data = try? JSONEncoder().encode(raw), let value = try? JSONSerialization.jsonObject(with: data), let pretty = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return "No raw object available." }
        let formatted = String(decoding: pretty, as: UTF8.self)
        Self.rawJSONCache.setObject(formatted as NSString, forKey: cacheKey)
        return formatted
    }

    private func list(_ value: JSONValue?, fallback: String = "") -> String {
        let values = value?.arrayValue?.compactMap(\.stringValue) ?? []
        return values.isEmpty ? fallback : values.joined(separator: ", ")
    }

    private func scalar(_ value: JSONValue?) -> String? {
        if let string = value?.stringValue { return string }
        if let number = value?.intValue { return String(number) }
        if let bool = value?.boolValue { return bool ? "true" : "false" }
        return nil
    }

    private func containerState(_ container: [String: JSONValue]?) -> String? {
        guard let state = container?["state"]?.objectValue else { return nil }
        if let waiting = state["waiting"]?.objectValue {
            let reason = waiting["reason"]?.stringValue ?? "Waiting"
            let message = waiting["message"]?.stringValue
            return message?.isEmpty == false ? "\(reason): \(message!)" : reason
        }
        if let terminated = state["terminated"]?.objectValue {
            let reason = terminated["reason"]?.stringValue ?? "Terminated"
            let code = terminated["exitCode"]?.intValue
            return code.map { "\(reason) (exit \($0))" } ?? reason
        }
        if state["running"] != nil { return "Running" }
        return nil
    }

    private func taintSummary(_ taint: [String: JSONValue]?) -> String? {
        guard let taint else { return nil }
        guard let key = taint["key"]?.stringValue else { return nil }
        let value = taint["value"]?.stringValue
        let effect = taint["effect"]?.stringValue ?? ""
        return "\(key)\(value?.isEmpty == false ? "=\(value!)" : "")\(effect.isEmpty ? "" : ":\(effect)")"
    }

    private func ruleSummary(_ rule: [String: JSONValue]) -> String {
        let verbs = list(rule["verbs"], fallback: "no verbs")
        if let urls = rule["nonResourceURLs"], !list(urls).isEmpty { return "\(verbs) · \(list(urls))" }
        return verbs
    }

    private func eventFooterParts(for event: ClusterEvent) -> [String] {
        var parts: [String] = []
        if event.count > 1 {
            parts.append("Count: \(event.count)")
        }
        if let source = event.source, !source.isEmpty {
            parts.append(source)
        }
        return parts
    }

    private func helmReleaseName(_ resource: ResourceSummary) -> String? {
        if let name = resource.labels?["name"], !name.isEmpty { return name }
        return resource.raw?.objectValue?["metadata"]?.objectValue?["annotations"]?.objectValue?["meta.helm.sh/release-name"]?.stringValue
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available": .green
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted": .red
        case "pending", "terminating", "progressing", "containercreating", "podinitializing": .orange
        default: .secondary
        }
    }

    private func statusSymbol(for status: String) -> String? {
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available": "checkmark.circle.fill"
        case "succeeded", "completed": "checkmark.circle"
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted": "xmark.circle.fill"
        case "pending", "terminating", "progressing", "containercreating", "podinitializing": "clock.fill"
        default: nil
        }
    }

    private func symbol(for kind: String) -> String {
        switch kind {
        case "Pod": "shippingbox"
        case "Node": "server.rack"
        case "Namespace": "square.stack.3d.up"
        case "Event": "bell"
        case "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet": "cube.box"
        case "Job": "play.rectangle"
        case "CronJob": "clock"
        case "Service", "Ingress", "EndpointSlice": "point.3.connected.trianglepath.dotted"
        case "NetworkPolicy": "shield.lefthalf.filled"
        case "ConfigMap": "doc.text"
        case "Secret": "key"
        case "ServiceAccount": "person.badge.key"
        case "PersistentVolume", "PersistentVolumeClaim", "StorageClass": "externaldrive"
        case "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding": "lock.shield"
        default: "cube"
        }
    }
}
