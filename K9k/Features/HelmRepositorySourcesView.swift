import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Inspects an explicitly selected Helm repository configuration without
/// loading registry config, revealing credentials, or contacting any server.
struct HelmRepositorySourcesView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var inspection: HelmRepositoryInspection?
    @State private var filename: String?
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Choose a Helm `repositories.yaml` file to inspect public repository names and credential-free HTTP(S) endpoints. K9k never reads registry credentials, displays passwords/tokens, or fetches a chart from this screen.")
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    Button("Choose Repository Configuration…") { chooseConfiguration() }
                        .disabled(isLoading)
                }
                if let filename {
                    Section("Selected File") { Text(filename).textSelection(.enabled) }
                }
                if isLoading {
                    Section { ProgressView("Inspecting repository metadata…") }
                }
                if let inspection {
                    Section("Available Sources") {
                        if inspection.repositories.isEmpty {
                            Text("No credential-free HTTP(S) repositories were found.")
                                .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        }
                        ForEach(inspection.repositories) { repository in
                            LabeledContent(repository.name, value: repository.url)
                                .textSelection(.enabled)
                        }
                    }
                    if !inspection.warnings.isEmpty {
                        Section("Ignored Entries") {
                            ForEach(Array(inspection.warnings.enumerated()), id: \.offset) { _, warning in
                                Label(warning, systemImage: "exclamationmark.shield")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if let errorMessage {
                    Section("Unavailable") {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Helm Repository Sources")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 760, minHeight: 430)
    }

    private func chooseConfiguration() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.yaml]
        if store.isDisposableOnly {
            panel.directoryURL = FileManager.default.temporaryDirectory
        }
        Task { @MainActor in
            let response = await panel.begin()
            guard response == .OK, let url = panel.url else { return }
            let acquired = url.startAccessingSecurityScopedResource()
            defer {
                if acquired { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try BoundedFileReader.readRegularFile(at: url, maxBytes: FeatureLimits.maxHelmConfigBytes)
                guard let document = String(data: data, encoding: .utf8) else {
                    throw CoreError(code: "invalidRepositoryConfig", message: "Repository configuration must be UTF-8 YAML no larger than 1 MiB.")
                }
                filename = url.lastPathComponent
                await inspect(document)
            } catch {
                inspection = nil
                filename = nil
                errorMessage = "K9k could not read that repository configuration: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
            }
        }
    }

    private func inspect(_ document: String) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            inspection = try await store.inspectHelmRepositories(document: document)
        } catch {
            inspection = nil
            errorMessage = "K9k could not inspect this repository configuration: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }
}
