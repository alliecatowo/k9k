import SwiftUI

struct DebugContainerView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let resource: ResourceSummary
    @Binding var isPresented: Bool

    @State private var image = "busybox:1.36"
    @State private var target = ""
    @State private var confirmationPresented = false
    @State private var isCreating = false
    @State private var access: AccessReview?
    @State private var createdResult: PodDebugResult?
    @State private var inlineError: String?

    private var liveResource: ResourceSummary {
        store.resource(for: resource.id) ?? resource
    }

    private var containers: [String] {
        liveResource.raw?.objectValue?["spec"]?.objectValue?["containers"]?.arrayValue?.compactMap {
            $0.objectValue?["name"]?.stringValue
        } ?? []
    }

    private var trimmedImage: String {
        image.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isImageValid: Bool {
        OCIImageReferenceValidator.isValid(trimmedImage)
    }

    private var missingNamespace: Bool {
        liveResource.namespace?.isEmpty != false
    }

    private var canCreate: Bool {
        !isCreating
            && !store.isReadOnly
            && !missingNamespace
            && access?.allowed == true
            && isImageValid
            && !target.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.isReadOnly {
                    Section {
                        Label("Read-only Mode blocks adding ephemeral debug containers.", systemImage: "lock.fill")
                            .foregroundStyle(.orange)
                    }
                } else if missingNamespace {
                    Section {
                        Label("A namespaced Pod is required to add an ephemeral container.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                } else if let access, !access.allowed {
                    Section {
                        Label(
                            SensitiveMetadataRedactor.redactText(access.reason ?? "The active Kubernetes identity is not authorized to add ephemeral containers."),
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

                Section("Target") {
                    LabeledContent("Pod", value: "\(liveResource.namespace ?? "—") / \(liveResource.name)")
                    if containers.isEmpty {
                        if liveResource.raw == nil {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Waiting for Pod details…")
                                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                            }
                        } else {
                            Text("No regular containers were found in this Pod specification.")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Picker("Target container", selection: $target) {
                            ForEach(containers, id: \.self) { Text($0).tag($0) }
                        }
                        .disabled(isCreating)
                    }
                    Text("The debug container shares the target container's process namespace when the cluster supports it.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }

                Section("Debug image") {
                    TextField("Image", text: $image)
                        .disabled(isCreating || store.isReadOnly)
                    if !trimmedImage.isEmpty && !isImageValid {
                        Text("Enter a valid OCI image reference (no whitespace, leading '-', or local file schemes).")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text("K9k starts `/bin/sh` in a new ephemeral container. Admission, image policy, and Pod security restrictions still apply.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }

                if let result = createdResult {
                    Section("Created") {
                        LabeledContent("Container", value: result.container)
                        Text("Refresh the Pod, then select the new container in Pod Terminal to connect.")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Debug Container")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { isPresented = false }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    HStack(spacing: 8) {
                        if isCreating { ProgressView().controlSize(.small) }
                        Button("Create…", role: .destructive) { confirmationPresented = true }
                            .disabled(!canCreate)
                    }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 380)
        .interactiveDismissDisabled(isCreating)
        .onAppear {
            if target.isEmpty { target = containers.first ?? "" }
        }
        .onChange(of: containers) { _, updated in
            if target.isEmpty || !updated.contains(target) {
                target = updated.first ?? ""
            }
        }
        .task {
            access = await store.podDebugAccess(for: liveResource)
        }
        .confirmationDialog("Create debug container?", isPresented: $confirmationPresented, titleVisibility: .visible) {
            Button("Create Ephemeral Container", role: .destructive) {
                create()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This adds an ephemeral container running “\(trimmedImage)” targeting “\(target)” on Pod “\(liveResource.name)”. It cannot be removed without replacing the Pod.")
        }
    }

    private func create() {
        guard canCreate else { return }
        let selectedImage = trimmedImage
        let selectedTarget = target
        isCreating = true
        inlineError = nil
        Task {
            defer { isCreating = false }
            switch await store.createDebugContainerResult(for: liveResource, image: selectedImage, targetContainer: selectedTarget) {
            case .success(let result):
                createdResult = result
            case .failure(let error):
                if !(error is CancellationError) {
                    inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
                }
            }
        }
    }
}
