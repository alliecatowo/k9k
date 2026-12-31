import SwiftUI

/// Parses and validates Kubernetes `int32` replica counts.
enum ScaleReplicaValidator {
    static func parse(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let value = Int(trimmed),
              value >= 0,
              value <= Int(Int32.max) else {
            return nil
        }
        return value
    }
}

struct ScaleWorkloadView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let resource: ResourceSummary
    let type: ResourceType
    @Binding var isPresented: Bool

    @State private var replicas = ""
    @State private var isScaling = false
    @State private var access: AccessReview?
    @State private var inlineError: String?
    @State private var confirmScale = false
    @State private var pendingReplicas: Int?

    private var currentReplicas: Int {
        let live = store.resource(for: resource.id) ?? resource
        return live.raw?.objectValue?["spec"]?.objectValue?["replicas"]?.intValue ?? 1
    }

    private var parsedReplicas: Int? {
        ScaleReplicaValidator.parse(replicas)
    }

    private var canScale: Bool {
        !isScaling
            && !store.isReadOnly
            && access?.allowed == true
            && parsedReplicas != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Scale Workload")
                    .font(.title2.weight(.semibold))
                Text("\(resource.kind) · \(resource.name) · \(resource.namespace ?? "cluster scope")")
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            }

            if store.isReadOnly {
                Label("Read-only Mode is enabled. Disable it before scaling workloads.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let access, !access.allowed {
                Label(
                    SensitiveMetadataRedactor.redactText(access.reason ?? "The active identity is not authorized to scale this workload."),
                    systemImage: "xmark.shield.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .textSelection(.enabled)
            }

            Form {
                TextField("Replicas", text: $replicas)
                    .disabled(isScaling || store.isReadOnly)
                LabeledContent("Current", value: "\(currentReplicas)")
                    .monospacedDigit()
                if parsedReplicas == nil && !replicas.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Enter a whole number between 0 and \(Int32.max).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .formStyle(.grouped)

            if let inlineError {
                Label(inlineError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isScaling)
                Spacer()
                if isScaling {
                    ProgressView().controlSize(.small)
                }
                Button("Scale…") {
                    guard let desired = parsedReplicas else {
                        inlineError = "Enter a whole-number replica count between 0 and \(Int32.max)."
                        return
                    }
                    inlineError = nil
                    pendingReplicas = desired
                    confirmScale = true
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canScale)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(isScaling)
        .onAppear {
            replicas = "\(currentReplicas)"
        }
        .task {
            access = await store.scaleAccess(for: resource, type: type)
        }
        .confirmationDialog(
            (pendingReplicas == 0)
                ? "Scale \(resource.kind) “\(resource.name)” to 0 replicas?"
                : "Scale \(resource.kind) “\(resource.name)” to \(pendingReplicas ?? 0) replicas?",
            isPresented: $confirmScale,
            titleVisibility: .visible
        ) {
            if let desired = pendingReplicas {
                Button(
                    desired == 0 ? "Scale to 0 (Outage)" : "Scale to \(desired)",
                    role: desired == 0 ? .destructive : nil
                ) {
                    scale(to: desired)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if pendingReplicas == 0 {
                Text("Scaling \(resource.kind) “\(resource.name)” from \(currentReplicas) to 0 terminates all running replicas and causes an immediate service outage.")
            } else {
                Text("K9k will update \(resource.kind) “\(resource.name)” from \(currentReplicas) to \(pendingReplicas ?? 0) replica\(pendingReplicas == 1 ? "" : "s") using a UID-preconditioned scale request.")
            }
        }
    }

    private func scale(to desired: Int) {
        isScaling = true
        inlineError = nil
        Task {
            defer { isScaling = false }
            switch await store.scaleWorkload(resource, type: type, to: desired) {
            case .success:
                isPresented = false
            case .failure(let error):
                if !(error is CancellationError) {
                    inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
                }
            }
        }
    }
}
