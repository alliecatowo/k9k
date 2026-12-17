import SwiftUI

/// A bounded native rollout history routed through ClusterStore's active
/// context-synchronized helper. It is intentionally metadata-only: the helper
/// never transfers historical PodTemplates, and the only mutation path reuses
/// the existing UID-checked inactive ReplicaSet rollback operation.
struct RolloutHistorySection: View {
    @Environment(ClusterStore.self) private var store
    let resource: ResourceSummary
    let type: ResourceType

    @State private var selectedRevision: RolloutRevision?

    private var history: RolloutHistory? {
        store.rolloutHistoryResourceID == resource.id ? store.rolloutHistory : nil
    }

    private var diagnostic: OperationalDiagnostic? {
        store.rolloutHistoryResourceID == resource.id ? store.rolloutDiagnostic : nil
    }

    private var isLoading: Bool {
        store.rolloutHistoryResourceID == resource.id && store.isLoadingRolloutHistory
    }

    var body: some View {
        Section("Revision History") {
            if isLoading && history == nil {
                LabeledContent("Revisions") { ProgressView().controlSize(.small) }
            } else if let history {
                if history.revisions.isEmpty {
                    Text("No Kubernetes-owned revision objects were found.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(history.revisions) { revision in
                        Button { selectedRevision = revision } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 9) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(revision.revision?.isEmpty == false ? "Revision \(revision.revision!)" : revision.name)
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(revision.name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(revision.name)
                                }
                                Spacer(minLength: 8)
                                Text(revision.status)
                                    .font(.caption)
                                    .foregroundStyle(statusColor(revision.status))
                                    .fixedSize()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(history.workloadKind) revision \(revision.revision ?? revision.name), \(revision.status)")
                        .accessibilityHint("Opens revision metadata and guarded rollback availability")
                    }
                }
                if history.truncated {
                    Text("Showing the newest \(history.revisions.count) matching revisions; additional history was not read.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(history.workloadKind == "Deployment" ? "Only inactive ReplicaSets may offer a guarded rollback after an access review." : "Kubernetes exposes these controller revisions for review; K9k does not infer a template rollback for this workload kind.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Refresh Revision History") {
                    Task { await store.loadRolloutHistory(for: resource, type: type) }
                }
                .disabled(isLoading)
            } else if let diagnostic {
                let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
                LabeledContent("History", value: diagnostic.category == .forbidden ? "Permission Denied" : "Unavailable")
                if !guidance.isEmpty {
                    Text(guidance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    Button("Try Again") {
                        Task { await store.loadRolloutHistory(for: resource, type: type) }
                    }
                    if let prefill = diagnostic.accessCheckPrefill {
                        Button("Check Access…") { store.openAccessCheck(prefill: prefill) }
                    }
                }
                .controlSize(.small)
                DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
            } else {
                Button("Load Revision History") {
                    Task { await store.loadRolloutHistory(for: resource, type: type) }
                }
                .accessibilityHint("Loads bounded Kubernetes revision metadata for the active context")
            }
        }
        .sheet(item: $selectedRevision) { revision in
            if let history {
                RolloutRevisionInspectionView(history: history, revision: revision)
            }
        }
        .onChange(of: resource.id) { _, _ in selectedRevision = nil }
        .onChange(of: store.selectedContext?.id) { _, _ in selectedRevision = nil }
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "current", "active": .green
        case "updating": .orange
        default: .secondary
        }
    }
}

struct RolloutRevisionInspectionView: View {
    static let readOnlyRollbackGuidance = "Use Cluster → Read-only Mode (⌥⌘L) or Settings (⌘,) to disable Read-only Mode before rolling back this Deployment."

    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let history: RolloutHistory
    let revision: RolloutRevision
    @State private var confirmationPresented = false
    @State private var isRollingBack = false
    @State private var accessCheckPrefill: AccessCheckPrefill?

    private var canRollback: Bool {
        !store.isReadOnly && history.workloadKind == "Deployment" && revision.kind == "ReplicaSet" && revision.rollbackEligible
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
                        if let prefill = diagnostic.accessCheckPrefill {
                            Button("Check Update Access…") { accessCheckPrefill = prefill }
                                .controlSize(.small)
                        }
                        DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
                    }
                }
                Section("Revision") {
                    LabeledContent("Workload", value: "\(history.workloadKind) \(history.workloadName)")
                    LabeledContent("Revision", value: revision.revision?.isEmpty == false ? revision.revision! : "Not annotated")
                    LabeledContent("Source", value: "\(revision.kind) \(revision.name)")
                    LabeledContent("Status", value: revision.status)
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
                    } else if store.isReadOnly && history.workloadKind == "Deployment" && revision.kind == "ReplicaSet" && revision.rollbackEligible {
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
}
