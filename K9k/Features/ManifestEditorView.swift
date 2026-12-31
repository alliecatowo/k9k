import SwiftUI

/// YAML is fetched in canonical, editable form by the helper. The editor never
/// invents a resource identity: every validation and apply pins the object's
/// original UID and lets Kubernetes admission perform the final validation.
struct ManifestEditorView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let resource: ResourceSummary
    let type: ResourceType

    @State private var document: ManifestDocument?
    @State private var editAccess: AccessReview?
    @State private var source = ""
    @State private var isLoading = false
    @State private var isWorking = false
    @State private var loadError: String?
    @State private var inlineError: String?
    @State private var validationMessage: String?
    @State private var secretAcknowledged = false
    @State private var applyConfirmation = false
    @State private var confirmDiscardOnReload = false
    @State private var confirmDiscardOnClose = false
    @State private var diffResult: ManifestDiffResult?
    @State private var diffPresented = false

    private var isSecret: Bool { resource.kind == "Secret" }
    private var hasUnsavedChanges: Bool { document != nil && source != document?.yaml }
    private var canApply: Bool {
        document != nil
            && hasUnsavedChanges
            && !isWorking
            && !store.isReadOnly
            && editAccess?.allowed == true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Edit Manifest").font(.headline)
                    Text("\(resource.kind) · \(resource.namespace ?? "cluster") / \(resource.name)")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                if let validationMessage {
                    Text(validationMessage)
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        .lineLimit(2)
                }
                Button("Close") {
                    if hasUnsavedChanges {
                        confirmDiscardOnClose = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
            }
            .padding()
            Divider()

            if store.isReadOnly {
                banner(
                    icon: "lock.fill",
                    color: .orange,
                    text: "Read-only Mode is enabled. You can inspect and validate this manifest, but editing and applying are disabled."
                )
            } else if let editAccess, !editAccess.allowed {
                banner(
                    icon: "xmark.shield.fill",
                    color: .orange,
                    text: SensitiveMetadataRedactor.redactText(editAccess.reason ?? "The active Kubernetes identity is not authorized to patch this resource.")
                )
            }

            if isSecret && secretAcknowledged {
                banner(
                    icon: "exclamationmark.shield.fill",
                    color: .orange,
                    text: "This manifest contains Secret data. Avoid copying or sharing it unless required."
                )
            }

            if let inlineError {
                banner(icon: "exclamationmark.triangle.fill", color: .red, text: inlineError)
            }

            Group {
                if isSecret && !secretAcknowledged {
                    ContentUnavailableView {
                        Label("Secret Manifest Hidden", systemImage: "lock.shield")
                    } description: {
                        Text("Secret manifests contain sensitive values. Explicitly reveal this manifest to load and display it.")
                    } actions: {
                        Button("Reveal Secret Manifest") { secretAcknowledged = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isLoading {
                    ContentUnavailableView(
                        "Loading Manifest",
                        systemImage: "doc.text",
                        description: Text("Reading a canonical editable form from Kubernetes.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if document == nil {
                    ContentUnavailableView {
                        Label("Could Not Load Manifest", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError ?? "Kubernetes did not return an editable manifest for this resource.")
                    } actions: {
                        Button("Retry") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SyntaxHighlightingEditor(
                        source: $source,
                        language: .yaml,
                        isEditable: !isWorking && !store.isReadOnly,
                        accessibilityLabel: "Editable YAML manifest for \(resource.kind) \(resource.name)"
                    )
                    .padding(12)
                    .background(.background)
                }
            }

            Divider()
            HStack(spacing: 10) {
                Text("K9k removes status and API-server metadata; it dry-runs before every apply.")
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                Spacer()
                Button("Reload") {
                    if hasUnsavedChanges {
                        confirmDiscardOnReload = true
                    } else {
                        Task { await load() }
                    }
                }
                .disabled(isLoading || isWorking || (isSecret && !secretAcknowledged))
                Button("Compare with Live") { compareWithLive() }
                    .disabled(document == nil || isWorking)
                Button("Validate") { validate() }
                    .disabled(document == nil || isWorking)
                Button("Apply…") { applyConfirmation = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canApply)
            }
            .padding()
        }
        .frame(minWidth: 820, minHeight: 620)
        .interactiveDismissDisabled(isWorking)
        .task(id: secretAcknowledged) {
            if !isSecret || secretAcknowledged {
                await load()
            }
        }
        .sheet(isPresented: $diffPresented) {
            if let diffResult { ManifestDiffView(result: diffResult) }
        }
        .confirmationDialog("Apply this manifest?", isPresented: $applyConfirmation, titleVisibility: .visible) {
            Button("Apply", role: .destructive) { apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("K9k will dry-run this exact YAML, then server-side apply it only if the selected object's UID still matches.")
        }
        .confirmationDialog("Discard unsaved edits and reload?", isPresented: $confirmDiscardOnReload, titleVisibility: .visible) {
            Button("Discard & Reload", role: .destructive) { Task { await load() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved YAML changes will be replaced with the current cluster state.")
        }
        .confirmationDialog("Discard unsaved edits and close?", isPresented: $confirmDiscardOnClose, titleVisibility: .visible) {
            Button("Discard & Close", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved YAML changes have not been applied to Kubernetes.")
        }
    }

    private func banner(icon: String, color: Color, text: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(color == .red ? .red : .primary)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(color.opacity(0.08))
            Divider()
        }
    }

    private func load() async {
        isLoading = true
        loadError = nil
        inlineError = nil
        validationMessage = nil
        defer { isLoading = false }
        do {
            async let loaded = store.fetchManifest(type: type, resource: resource)
            async let access = store.manifestEditAccess(type: type, resource: resource)
            let (manifest, review) = try await (loaded, access)
            guard !Task.isCancelled else { return }
            document = manifest
            source = manifest.yaml
            editAccess = review
        } catch is CancellationError {
            return
        } catch {
            document = nil
            loadError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }

    private func validate() {
        guard let document else { return }
        isWorking = true
        validationMessage = nil
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                _ = try await store.validateManifest(type: type, document: document, source: source)
                validationMessage = "Validated by Kubernetes — no changes applied."
            } catch {
                validationMessage = "Validation failed."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func compareWithLive() {
        guard let document else { return }
        isWorking = true
        validationMessage = nil
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                diffResult = try await store.diffManifest(type: type, document: document, source: source)
                diffPresented = true
            } catch {
                validationMessage = "Comparison failed."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func apply() {
        guard let document else { return }
        isWorking = true
        validationMessage = nil
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                let result = try await store.applyManifest(type: type, document: document, source: source)
                self.document = result.manifest
                source = result.manifest.yaml
                validationMessage = "Applied by Kubernetes."
                await store.loadResources()
            } catch {
                validationMessage = "Apply failed."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }
}
