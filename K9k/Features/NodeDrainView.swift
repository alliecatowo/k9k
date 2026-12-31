import SwiftUI

/// A deliberately conservative native replacement for `k9s` drain. The
/// backend only uses the eviction API; this sheet makes the two material
/// choices visible before it asks Kubernetes to begin evicting Pods.
struct NodeDrainView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let node: ResourceSummary
    @Binding var isPresented: Bool

    @State private var deleteEmptyDirData = false
    @State private var confirmationPresented = false
    @State private var isDraining = false
    @State private var drainAccess: AccessReview?
    @State private var drainResult: NodeDrainResult?
    @State private var inlineError: String?

    private var liveNode: ResourceSummary {
        store.resource(for: node.id) ?? node
    }

    private var isCordoned: Bool {
        liveNode.raw?.objectValue?["spec"]?.objectValue?["unschedulable"]?.boolValue == true
    }

    private var canDrain: Bool {
        !isDraining && !store.isReadOnly && isCordoned && drainAccess?.allowed == true
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.isReadOnly {
                    Section {
                        Label("Read-only Mode blocks draining nodes.", systemImage: "lock.fill")
                            .foregroundStyle(.orange)
                    }
                } else if let drainAccess, !drainAccess.allowed {
                    Section {
                        Label(
                            SensitiveMetadataRedactor.redactText(drainAccess.reason ?? "The active Kubernetes identity is not authorized to create Pod evictions."),
                            systemImage: "xmark.shield.fill"
                        )
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                    }
                }

                if let inlineError {
                    Section {
                        Label(inlineError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }

                Section("Node") {
                    LabeledContent("Name", value: liveNode.name)
                    LabeledContent("Scheduling", value: isCordoned ? "Cordoned" : "Schedulable")
                }

                Section("Drain safeguards") {
                    Text("K9k uses the Kubernetes eviction API. PodDisruptionBudgets and each Pod's termination grace period remain in force; K9k never force-deletes Pods.")
                        .font(.callout)
                    Text("DaemonSet and mirror Pods remain on the node. They are reported in the result, not silently removed.")
                        .font(.callout)
                    Toggle("Delete emptyDir data", isOn: $deleteEmptyDirData)
                        .disabled(isDraining || store.isReadOnly)
                    Text("Enable only if data held in emptyDir volumes may be discarded when their Pods are evicted.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }

                if !isCordoned {
                    Section {
                        Label("Cordon this node before draining it.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }

                if isDraining {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Evicting eligible Pods from \(liveNode.name)…")
                                .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        }
                    }
                }

                if let result = drainResult {
                    drainResultSections(result)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Drain Node")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { isPresented = false }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isDraining)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Drain Node…", role: .destructive) { confirmationPresented = true }
                        .disabled(!canDrain)
                }
            }
        }
        .frame(minWidth: 540, minHeight: 470)
        .interactiveDismissDisabled(isDraining)
        .task {
            drainAccess = await store.nodeDrainAccessReview()
        }
        .confirmationDialog("Drain \(liveNode.name)?", isPresented: $confirmationPresented, titleVisibility: .visible) {
            Button("Evict Eligible Pods", role: .destructive) {
                startDrain()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Eligible Pods will be evicted through Kubernetes. PodDisruptionBudgets can delay or reject individual evictions.")
        }
    }

    private func startDrain() {
        guard canDrain else { return }
        let targetNode = liveNode
        let deleteEmpty = deleteEmptyDirData
        isDraining = true
        inlineError = nil
        drainResult = nil
        Task {
            defer { isDraining = false }
            switch await store.drainNode(targetNode, deleteEmptyDirData: deleteEmpty) {
            case .success(let result):
                drainResult = result
            case .failure(let error):
                if !(error is CancellationError) {
                    inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
                }
            }
        }
    }

    @ViewBuilder private func drainResultSections(_ result: NodeDrainResult) -> some View {
        Section("Drain result") {
            LabeledContent("Evictions accepted", value: "\(result.evicted.count)").monospacedDigit()
            LabeledContent("Skipped", value: "\(result.skipped.count)").monospacedDigit()
            LabeledContent("Blocked", value: "\(result.blocked.count)").monospacedDigit()
            LabeledContent("Failures", value: "\(result.failures.count)").monospacedDigit()
        }
        drainPods("Evicted", pods: result.evicted, tint: .green)
        drainPods("Skipped", pods: result.skipped, tint: ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
        drainPods("Blocked", pods: result.blocked, tint: .orange)
        drainPods("Failures", pods: result.failures, tint: .red)
    }

    @ViewBuilder private func drainPods(_ title: String, pods: [NodeDrainPod], tint: Color) -> some View {
        if !pods.isEmpty {
            Section(title) {
                ForEach(pods) { pod in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(pod.namespace)/\(pod.name)").fontWeight(.medium)
                        Text(pod.reason).font(.caption).foregroundStyle(tint).textSelection(.enabled)
                    }
                }
            }
        }
    }
}
