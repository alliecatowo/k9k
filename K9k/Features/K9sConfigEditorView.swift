import SwiftUI

struct K9sConfigEditorView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let name: String

    @State private var document: K9sConfigDocument?
    @State private var draft = ""
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var inlineError: String?
    @State private var confirmSave = false
    @State private var confirmDiscardClose = false
    @State private var isSaving = false

    private var hasUnsavedChanges: Bool {
        document?.name == name && draft != document?.content
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Edit \(name).yaml").font(.headline)
                    if let doc = document, doc.name == name {
                        Text(SensitiveMetadataRedactor.redactPath(doc.path))
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    } else {
                        Text(isLoading ? "Loading K9s configuration…" : "Configuration unavailable")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                }
                Spacer()
                Button("Close") {
                    if hasUnsavedChanges {
                        confirmDiscardClose = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving)
            }
            .padding()
            Divider()

            if store.isReadOnly {
                banner(
                    icon: "lock.fill",
                    color: .orange,
                    text: "Read-only Mode is enabled. Editing and saving K9s configuration files are disabled."
                )
            }

            if name == "plugins" {
                banner(
                    icon: "exclamationmark.triangle.fill",
                    color: .orange,
                    text: "plugins.yaml defines host commands executed directly on your Mac. Review every command and argument carefully."
                )
            }

            if let inlineError {
                banner(icon: "exclamationmark.triangle.fill", color: .red, text: inlineError)
            }

            Group {
                if isLoading {
                    ProgressView("Loading \(name).yaml…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if document?.name != name {
                    ContentUnavailableView {
                        Label("Could Not Load \(name).yaml", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError ?? "K9k could not read this K9s configuration file.")
                    } actions: {
                        Button("Retry") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SyntaxHighlightingEditor(
                        source: $draft,
                        language: .yaml,
                        isEditable: !isSaving && !store.isReadOnly,
                        accessibilityLabel: "K9s configuration editor for \(name).yaml"
                    )
                    .padding(8)
                }
            }

            Divider()
            HStack {
                Text("Saved only after YAML compatibility validation and confirmation.")
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                Spacer()
                Button("Save…") { confirmSave = true }
                    .disabled(document?.name != name || isLoading || isSaving || store.isReadOnly || !hasUnsavedChanges)
            }
            .padding()
        }
        .frame(minWidth: 760, minHeight: 540)
        .interactiveDismissDisabled(isSaving)
        .task { await load() }
        .confirmationDialog("Save \(name).yaml?", isPresented: $confirmSave, titleVisibility: .visible) {
            Button("Save", role: .destructive) { Task { await save() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("K9k will validate the K9s-compatible YAML and refuse to overwrite a file changed since you opened it.")
        }
        .confirmationDialog("Discard unsaved edits to \(name).yaml?", isPresented: $confirmDiscardClose, titleVisibility: .visible) {
            Button("Discard & Close", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved changes have not been written to disk.")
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
        document = nil
        draft = ""
        defer { isLoading = false }
        do {
            let loaded = try await store.fetchK9sConfigDocument(named: name)
            guard !Task.isCancelled else { return }
            document = loaded
            draft = loaded.content
        } catch is CancellationError {
            return
        } catch {
            loadError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }

    private func save() async {
        guard let document, document.name == name, !store.isReadOnly else { return }
        isSaving = true
        inlineError = nil
        defer { isSaving = false }
        do {
            let saved = try await store.writeK9sConfigDocument(document, content: draft)
            self.document = saved
            draft = saved.content
            dismiss()
        } catch {
            inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }
}
