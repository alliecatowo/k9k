import SwiftUI

/// A bounded native rollout history routed through ClusterStore's active
/// context-synchronized helper. It is intentionally metadata-only: the helper
/// never transfers historical PodTemplates, and the only mutation path reuses
/// the existing UID-checked inactive ReplicaSet rollback operation.
private struct RolloutRevisionInspectionTarget: Identifiable {
    let history: RolloutHistory
    let revision: RolloutRevision
    let changeCause: String?
    let restartedAt: String?
    var id: String { "\(history.workloadKind)|\(history.namespace)|\(history.workloadName)|\(revision.id)" }
}

struct RolloutHistorySection: View {
    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter: WorkspaceCommandRouter?
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    let resource: ResourceSummary
    let type: ResourceType

    @State private var inspectionTarget: RolloutRevisionInspectionTarget?
    @State private var contextManagerPresented = false

    private var secondaryTextColor: Color {
        ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
    }

    private var liveResource: ResourceSummary {
        store.resource(for: resource.id) ?? resource
    }

    private var history: RolloutHistory? {
        store.rolloutHistoryResourceID == resource.id ? store.rolloutHistory : nil
    }

    private var diagnostic: OperationalDiagnostic? {
        store.rolloutHistoryResourceID == resource.id ? store.rolloutDiagnostic : nil
    }

    private var isLoading: Bool {
        store.rolloutHistoryResourceID == resource.id && store.isLoadingRolloutHistory
    }

    private var workloadMetadata: RolloutWorkloadMetadata {
        if let history, liveResource.kind != history.workloadKind {
            return RolloutWorkloadMetadata(changeCause: nil, restartedAt: nil, strategySummary: nil)
        }
        return RolloutWorkloadMetadata.extract(from: liveResource)
    }

    var body: some View {
        Section("Revision History") {
            if isLoading && history == nil {
                LabeledContent("History") {
                    ProgressView().controlSize(.small)
                }
                Text("Loading bounded Kubernetes revision metadata…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let history {
                if history.revisions.isEmpty {
                    emptyHistoryContent(for: history)
                } else {
                    timelineSummaryHeader(for: history)
                    revisionTimelineList(for: history)
                }
                if history.truncated {
                    Text("Showing the newest \(history.revisions.count) matching revisions; additional history was not read.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(history.workloadKind == "Deployment"
                    ? "Only inactive ReplicaSets may offer a guarded rollback after an access review."
                    : "Kubernetes exposes these controller revisions for review; K9k does not infer a template rollback for this workload kind.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Refresh Revision History") {
                        Task { await store.loadRolloutHistory(for: liveResource, type: type) }
                    }
                    .disabled(isLoading)
                    .accessibilityIdentifier("rolloutHistory.refreshButton")
                    if isLoading {
                        ProgressView().controlSize(.small)
                    }
                }
            } else if let diagnostic {
                diagnosticRecoveryContent(diagnostic)
            } else {
                Text("Inspect bounded revision metadata for \(liveResource.name) without transferring historical Pod templates.")
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Load Revision History") {
                    Task { await store.loadRolloutHistory(for: liveResource, type: type) }
                }
                .accessibilityHint("Loads bounded Kubernetes revision metadata for the active context")
                .accessibilityIdentifier("rolloutHistory.loadButton")
            }
        }
        .sheet(item: $inspectionTarget) { target in
            RolloutRevisionInspectionView(
                history: target.history,
                revision: target.revision,
                changeCause: target.changeCause,
                restartedAt: target.restartedAt
            )
        }
        .sheet(isPresented: $contextManagerPresented) {
            KubeconfigContextManagerView(isPresented: $contextManagerPresented)
        }
        .onChange(of: resource.id) { _, _ in inspectionTarget = nil }
        .onChange(of: store.contextSessionGeneration) { _, _ in inspectionTarget = nil }
    }

    @ViewBuilder
    private func emptyHistoryContent(for history: RolloutHistory) -> some View {
        let revisionObjects = history.workloadKind == "Deployment" ? "ReplicaSets" : "ControllerRevisions"
        VStack(alignment: .leading, spacing: 6) {
            Label("No Revision History", systemImage: "clock.arrow.circlepath")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text("No Kubernetes-owned \(revisionObjects) were found for \(history.workloadName). Revisions appear once Kubernetes records a controller snapshot.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let summary = workloadMetadata.strategySummary {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func timelineSummaryHeader(for history: RolloutHistory) -> some View {
        let activeCount = history.revisions.filter { isActiveTimelineEntry($0, in: history) }.count
        let previousCount = history.revisions.count - activeCount
        let rollbackCount = history.revisions.filter { !$0.active && $0.rollbackEligible }.count

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let currentLabel = currentRevisionSummary(for: history) {
                    Label(currentLabel, systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("\(history.revisions.count) revision\(history.revisions.count == 1 ? "" : "s")")
                        .font(.caption.weight(.semibold))
                }
                Spacer(minLength: 4)
                Text(revisionCountsSummary(total: history.revisions.count, active: activeCount, previous: previousCount, rollbackEligible: rollbackCount))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let updated = history.updatedRevision, !updated.isEmpty, updated != history.currentRevision {
                Label("Updating to \(updated)", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let changeCause = workloadMetadata.changeCause {
                HStack(alignment: .top, spacing: 4) {
                    Text("Change cause:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(changeCause)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(changeCause)
                }
            }

            if let restartedAt = workloadMetadata.restartedAt {
                Text("Last restart: \(restartedAt)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let strategySummary = workloadMetadata.strategySummary {
                Text(strategySummary)
                    .font(.caption2)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("rolloutHistory.summary")
    }

    @ViewBuilder
    private func revisionTimelineList(for history: RolloutHistory) -> some View {
        let activeEntries = history.revisions.filter { isActiveTimelineEntry($0, in: history) }
        let previousEntries = history.revisions.filter { !isActiveTimelineEntry($0, in: history) }

        if !activeEntries.isEmpty && !previousEntries.isEmpty {
            Text("Current & Active")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            ForEach(Array(activeEntries.enumerated()), id: \.element.id) { index, revision in
                revisionTimelineRow(
                    revision,
                    in: history,
                    isFirst: index == 0,
                    isLast: index == activeEntries.count - 1
                )
            }

            Text("Previous Revisions")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(secondaryTextColor)
                .textCase(.uppercase)
                .padding(.top, 4)
            ForEach(Array(previousEntries.enumerated()), id: \.element.id) { index, revision in
                revisionTimelineRow(
                    revision,
                    in: history,
                    isFirst: index == 0,
                    isLast: index == previousEntries.count - 1
                )
            }
        } else {
            ForEach(Array(history.revisions.enumerated()), id: \.element.id) { index, revision in
                revisionTimelineRow(
                    revision,
                    in: history,
                    isFirst: index == 0,
                    isLast: index == history.revisions.count - 1
                )
            }
        }
    }

    private func revisionTimelineRow(
        _ revision: RolloutRevision,
        in history: RolloutHistory,
        isFirst: Bool,
        isLast: Bool
    ) -> some View {
        let isActive = isActiveTimelineEntry(revision, in: history)
        let isUpdating = isUpdatingRevision(revision, in: history)
        let badgeColor = statusColor(revision.status)
        let revisionTitle = revision.revision?.isEmpty == false ? "Revision \(revision.revision!)" : revision.name
        let metadataLine = revisionMetadataSummary(revision, in: history)

        return Button {
            let isCurrent = isCurrentRevision(revision, in: history)
            let meta = liveResource.kind == history.workloadKind ? workloadMetadata : RolloutWorkloadMetadata(changeCause: nil, restartedAt: nil, strategySummary: nil)
            let target = RolloutRevisionInspectionTarget(
                history: history,
                revision: revision,
                changeCause: isCurrent ? meta.changeCause : nil,
                restartedAt: isCurrent ? meta.restartedAt : nil
            )
            if accessibilityReduceMotion {
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) { inspectionTarget = target }
            } else {
                inspectionTarget = target
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                timelineRail(isActive: isActive, isUpdating: isUpdating, isFirst: isFirst, isLast: isLast)
                    .padding(.top, 3)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(revisionTitle)
                            .font(.callout.weight(isActive ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(revision.status)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(badgeColor.opacity(0.12), in: Capsule())
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(secondaryTextColor)
                    }

                    Text(revision.name)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(revision.name)

                    Text(metadataLine)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(history.workloadKind) \(revisionTitle), \(revision.status), \(metadataLine)")
        .accessibilityHint("Opens revision metadata and guarded rollback availability")
    }

    private func timelineRail(isActive: Bool, isUpdating: Bool, isFirst: Bool, isLast: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(isFirst ? Color.clear : secondaryTextColor.opacity(0.32))
                .frame(width: 1.5, height: 4)
            Image(systemName: isUpdating ? "arrow.triangle.2.circlepath.circle.fill" : (isActive ? "circle.fill" : "circle"))
                .font(.system(size: isUpdating ? 11 : 8, weight: .semibold))
                .foregroundStyle(isUpdating
                    ? ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: colorScheme)
                    : (isActive
                        ? ResourceStatusStyle.statusColor(for: "active", contrast: colorSchemeContrast, colorScheme: colorScheme)
                        : secondaryTextColor))
                .frame(width: 12, height: 12)
            Rectangle()
                .fill(isLast ? Color.clear : secondaryTextColor.opacity(0.32))
                .frame(width: 1.5)
                .frame(minHeight: 16, maxHeight: .infinity)
        }
        .frame(width: 12)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func diagnosticRecoveryContent(_ diagnostic: OperationalDiagnostic) -> some View {
        let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
        LabeledContent("History", value: diagnostic.category == .forbidden ? "Permission Denied" : "Unavailable")
        Label(diagnostic.title, systemImage: diagnosticSymbol(for: diagnostic))
            .font(.caption.weight(.semibold))
            .foregroundStyle(diagnostic.category == .forbidden || diagnostic.category == .unauthorized ? .orange : .secondary)
        if !guidance.isEmpty {
            Text(guidance)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            Button("Retry") { retryHistory(for: diagnostic) }
                .disabled(isLoading)
            if let prefill = diagnostic.accessCheckPrefill {
                Button("Check Access…") { store.openAccessCheck(prefill: prefill) }
            }
            if diagnostic.canSwitchContext && store.contexts.count > 1 {
                Button("Switch Context…") { openContextSwitcher() }
            }
            if diagnostic.canChooseKubeconfig {
                Button("Choose Kubeconfig…") {
                    if let path = KubeconfigFilePicker.chooseFile() {
                        Task { await store.reloadKubeconfig(path: path) }
                    }
                }
            }
        }
        .controlSize(.small)
        DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
    }

    private func retryHistory(for diagnostic: OperationalDiagnostic) {
        Task {
            if diagnostic.category == .unauthorized {
                await store.reloadKubeconfig()
                guard store.connectionState == .ready else { return }
            }
            await store.loadRolloutHistory(for: liveResource, type: type)
        }
    }

    private func openContextSwitcher() {
        if let commandRouter {
            commandRouter.send(.openContextManager)
        } else {
            contextManagerPresented = true
        }
    }

    private func currentRevisionSummary(for history: RolloutHistory) -> String? {
        if let current = history.currentRevision, !current.isEmpty {
            return history.workloadKind == "Deployment" ? "Current: Revision \(current)" : "Current: \(current)"
        }
        if let active = history.revisions.first(where: \.active) {
            return active.revision?.isEmpty == false ? "Active: Revision \(active.revision!)" : "Active: \(active.name)"
        }
        return nil
    }

    private func revisionCountsSummary(total: Int, active: Int, previous: Int, rollbackEligible: Int) -> String {
        if rollbackEligible > 0 {
            return "\(total) total · \(rollbackEligible) rollback candidate\(rollbackEligible == 1 ? "" : "s")"
        }
        if active > 0 && previous > 0 {
            return "\(active) active · \(previous) previous"
        }
        return "\(total) revision\(total == 1 ? "" : "s")"
    }

    private func revisionMetadataSummary(_ revision: RolloutRevision, in history: RolloutHistory) -> String {
        let ageDisplay = revision.age.isEmpty
            ? revision.createdAt.formatted(date: .abbreviated, time: .shortened)
            : revision.age
        var parts = [revision.kind, ageDisplay]
        if history.workloadKind == "Deployment" && revision.kind == "ReplicaSet" && !revision.active && revision.rollbackEligible {
            parts.append(store.isReadOnly ? "Rollback (Read-only)" : "Rollback candidate")
        } else if isCurrentRevision(revision, in: history), let cause = workloadMetadata.changeCause {
            parts.append(cause)
        }
        return parts.joined(separator: " · ")
    }

    private func isCurrentRevision(_ revision: RolloutRevision, in history: RolloutHistory) -> Bool {
        guard let current = history.currentRevision, !current.isEmpty else {
            return revision.status.lowercased() == "current" || revision.active
        }
        if revision.kind == "ControllerRevision" {
            return revision.name == current
        }
        return revision.revision == current
    }

    private func isUpdatingRevision(_ revision: RolloutRevision, in history: RolloutHistory) -> Bool {
        if revision.status.lowercased() == "updating" { return true }
        guard let updated = history.updatedRevision, !updated.isEmpty, updated != history.currentRevision else {
            return false
        }
        return revision.kind == "ControllerRevision" ? revision.name == updated : revision.revision == updated
    }

    private func isActiveTimelineEntry(_ revision: RolloutRevision, in history: RolloutHistory) -> Bool {
        revision.active || isCurrentRevision(revision, in: history) || isUpdatingRevision(revision, in: history)
    }

    private func diagnosticSymbol(for diagnostic: OperationalDiagnostic) -> String {
        switch diagnostic.category {
        case .forbidden: "hand.raised.fill"
        case .unauthorized: "key.slash"
        default: "exclamationmark.triangle"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "current", "active": .green
        case "updating": .orange
        default: .secondary
        }
    }
}

private struct RolloutWorkloadMetadata {
    let changeCause: String?
    let restartedAt: String?
    let strategySummary: String?

    static func extract(from resource: ResourceSummary) -> RolloutWorkloadMetadata {
        let raw = resource.raw?.objectValue ?? [:]
        let annotations = raw["metadata"]?.objectValue?["annotations"]?.objectValue ?? [:]
        let spec = raw["spec"]?.objectValue ?? [:]

        let rawCause = annotations["kubernetes.io/change-cause"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let changeCause = (rawCause?.isEmpty == false) ? rawCause : nil

        let rawRestarted = annotations["kubectl.kubernetes.io/restartedAt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let restartedAt = (rawRestarted?.isEmpty == false) ? rawRestarted : nil

        let strategyType = spec["strategy"]?.objectValue?["type"]?.stringValue
            ?? spec["updateStrategy"]?.objectValue?["type"]?.stringValue
        let historyLimit = spec["revisionHistoryLimit"]?.intValue

        var strategyParts: [String] = []
        if let strategyType, !strategyType.isEmpty {
            strategyParts.append("Strategy: \(strategyType)")
        }
        if let historyLimit {
            strategyParts.append("History limit: \(historyLimit)")
        }
        let strategySummary = strategyParts.isEmpty ? nil : strategyParts.joined(separator: " · ")

        return RolloutWorkloadMetadata(
            changeCause: changeCause,
            restartedAt: restartedAt,
            strategySummary: strategySummary
        )
    }
}

struct RolloutRevisionInspectionView: View {
    static let readOnlyRollbackGuidance = "Use Cluster → Read-only Mode (⌥⌘L) or Settings (⌘,) to disable Read-only Mode before rolling back this Deployment."

    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter: WorkspaceCommandRouter?
    @Environment(\.dismiss) private var dismiss
    let history: RolloutHistory
    let revision: RolloutRevision
    var changeCause: String? = nil
    var restartedAt: String? = nil
    @State private var confirmationPresented = false
    @State private var isRollingBack = false
    @State private var accessCheckPrefill: AccessCheckPrefill?
    @State private var contextManagerPresented = false

    private var canRollback: Bool {
        !store.isReadOnly && history.workloadKind == "Deployment" && revision.kind == "ReplicaSet" && !revision.active && revision.rollbackEligible
    }

    private var timelineRelationSummary: String {
        if revision.active || revision.status.lowercased() == "current" {
            return "Active workload revision"
        }
        if revision.status.lowercased() == "updating" {
            return "Rollout update in progress"
        }
        if let current = history.currentRevision, !current.isEmpty {
            let label = history.workloadKind == "Deployment" ? "Revision \(current)" : current
            return "Previous revision (current: \(label))"
        }
        return "Previous revision"
    }

    var body: some View {
        NavigationStack {
            Form {
                if let diagnostic = store.rolloutRollbackDiagnostic {
                    Section("Rollback Recovery") {
                        let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
                        Label(diagnostic.title, systemImage: diagnostic.category == .forbidden ? "hand.raised.fill" : "exclamationmark.triangle")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.orange)
                        if !guidance.isEmpty {
                            Text(guidance)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                            if let prefill = diagnostic.accessCheckPrefill {
                                Button("Check Update Access…") { accessCheckPrefill = prefill }
                            }
                            if diagnostic.canSwitchContext && store.contexts.count > 1 {
                                Button("Switch Context…") {
                                    if let commandRouter {
                                        dismiss()
                                        commandRouter.send(.openContextManager)
                                    } else {
                                        contextManagerPresented = true
                                    }
                                }
                            }
                            if canRollback && diagnostic.category != .readOnly {
                                Button("Retry Rollback…") { confirmationPresented = true }
                                    .disabled(isRollingBack)
                            }
                        }
                        .controlSize(.small)
                        DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
                    }
                }
                Section("Revision") {
                    LabeledContent("Workload", value: "\(history.workloadKind) \(history.workloadName)")
                    LabeledContent("Revision", value: revision.revision?.isEmpty == false ? revision.revision! : "Not annotated")
                    LabeledContent("Timeline", value: timelineRelationSummary)
                    LabeledContent("Source", value: "\(revision.kind) \(revision.name)")
                    LabeledContent("Status") {
                        Text(revision.status)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(statusColor(revision.status))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(statusColor(revision.status).opacity(0.12), in: Capsule())
                    }
                    if let changeCause, !changeCause.isEmpty {
                        LabeledContent("Change cause") {
                            Text(changeCause)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    if let restartedAt, !restartedAt.isEmpty {
                        LabeledContent("Last restart", value: restartedAt)
                            .textSelection(.enabled)
                    }
                    LabeledContent("Created", value: revision.createdAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Age", value: revision.age)
                    LabeledContent("UID", value: revision.uid).textSelection(.enabled)
                }
                Section("Safety") {
                    if canRollback {
                        Label("This inactive ReplicaSet can be reviewed for rollback.", systemImage: "checkmark.shield")
                            .foregroundStyle(.green)
                        Text("K9k will re-check Deployment update permission and the ReplicaSet UID, owner, and inactive status immediately before replacing the Deployment template.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if store.isReadOnly && history.workloadKind == "Deployment" && revision.kind == "ReplicaSet" && !revision.active && revision.rollbackEligible {
                        Label("Read-only Mode is enabled.", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("rolloutRevision.readOnlyNotice")
                        Text(Self.readOnlyRollbackGuidance)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("rolloutRevision.readOnlyGuidance")
                    } else {
                        Text(history.workloadKind == "Deployment" ? "Only inactive Deployment-owned ReplicaSets are rollback candidates." : "This Kubernetes workload history is read-only; K9k does not infer a template rollback for this resource kind.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(revision.revision?.isEmpty == false ? "Revision \(revision.revision!)" : revision.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isRollingBack)
                }
                if canRollback {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Roll Back…", systemImage: "arrow.uturn.backward") { confirmationPresented = true }
                            .disabled(isRollingBack)
                            .accessibilityIdentifier("rolloutRevision.rollbackButton")
                    }
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 360, idealHeight: 420)
        .onAppear { store.rolloutRollbackDiagnostic = nil }
        .sheet(item: $accessCheckPrefill) { prefill in
            AccessCheckView(initialType: store.selectedResourceType, initialResource: nil, prefill: prefill)
        }
        .sheet(isPresented: $contextManagerPresented) {
            KubeconfigContextManagerView(isPresented: $contextManagerPresented)
        }
        .confirmationDialog("Roll Back \(history.workloadName) to This Revision?", isPresented: $confirmationPresented, titleVisibility: .visible) {
            Button("Roll Back", role: .destructive) {
                Task {
                    isRollingBack = true
                    defer { isRollingBack = false }
                    if await store.rollbackDeploymentRevision(revision, history: history) { dismiss() }
                }
            }
        } message: {
            Text("K9k will replace the current Deployment Pod template with the template from inactive ReplicaSet \(revision.name). This triggers a new rollout.")
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "current", "active": .green
        case "updating": .orange
        default: .secondary
        }
    }
}
