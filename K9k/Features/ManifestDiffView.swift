import AppKit
import SwiftUI

/// Native review surface for the exact server-side-apply preview.  It keeps
/// the unified form available for support/copy-paste while exposing semantic
/// field paths so operators do not have to mentally parse YAML indentation.
struct ManifestDiffView: View {
    enum Presentation: String, CaseIterable, Identifiable {
        case unified = "Unified Diff"
        case structured = "Changed Fields"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let result: ManifestDiffResult
    @State private var presentation: Presentation = .unified
    @State private var secretAcknowledged = false
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    private var isSecret: Bool { result.identity.kind == "Secret" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: result.changed ? "arrow.left.arrow.right" : "checkmark.circle")
                    .foregroundStyle(result.changed ? ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast) : Color.green)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Manifest Diff").font(.headline)
                    Text("\(result.identity.kind) · \(result.identity.namespace ?? "cluster") / \(result.identity.name)")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                Text(result.changed ? "\(result.changes.count) change\(result.changes.count == 1 ? "" : "s")" : "No changes")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(result.changed ? ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast) : Color.green)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()
            Picker("Diff presentation", selection: $presentation) {
                ForEach(Presentation.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .accessibilityLabel("Diff presentation")
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 10)
            Divider()

            if isSecret && !secretAcknowledged {
                ContentUnavailableView {
                    Label("Secret Diff Hidden", systemImage: "lock.shield")
                } description: {
                    Text("This diff may contain Secret data. Explicitly reveal it to inspect the changes.")
                } actions: {
                    Button("Reveal Secret Diff") { secretAcknowledged = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    switch presentation {
                    case .unified:
                        if result.changed {
                            SyntaxHighlightedTextView(
                                source: result.diff,
                                language: .diff,
                                accessibilityLabel: "Unified manifest diff for \(result.identity.kind) \(result.identity.name)"
                            )
                            .background(.background)
                        } else {
                            ContentUnavailableView(
                                "No Manifest Changes",
                                systemImage: "checkmark.circle",
                                description: Text("This manifest produces the same editable object as the current server state.")
                            )
                        }
                    case .structured:
                        structuredChanges
                    }
                }
            }

            Divider()
            HStack {
                Text("Live object and preview are UID-pinned. Preview uses non-forced server-side apply dry run; nothing was changed.")
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    .lineLimit(2)
                Spacer()
                Button {
                    SensitivePasteboard.copy(result.diff, concealed: isSecret)
                    didCopy = true
                    copyResetTask?.cancel()
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        didCopy = false
                        copyResetTask = nil
                    }
                } label: {
                    if didCopy {
                        Label("Copied", systemImage: "checkmark")
                    } else {
                        Text("Copy Diff")
                    }
                }
                .disabled(!result.changed || result.diff.isEmpty || (isSecret && !secretAcknowledged))
                .accessibilityHint(isSecret ? "Copies Secret diff using concealed and transient pasteboard flags" : "Copies the unified diff to the clipboard")
            }
            .padding()
        }
        .frame(minWidth: 860, minHeight: 620)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var structuredChanges: some View {
        Group {
            if result.changes.isEmpty {
                ContentUnavailableView(
                    "No Manifest Changes",
                    systemImage: "checkmark.circle",
                    description: Text("This manifest produces the same editable object as the current server state.")
                )
            } else {
                List(result.changes) { change in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(for: change.operation))
                            .foregroundStyle(color(for: change.operation))
                            .frame(width: 18)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(change.path).font(.system(.body, design: .monospaced))
                                Text(change.operation.capitalized)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(color(for: change.operation))
                            }
                            if let live = change.live {
                                Text("Live: \(live)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                                    .textSelection(.enabled)
                            }
                            if let preview = change.preview {
                                Text("Preview: \(preview)")
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.inset)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if result.truncated {
                Label("Showing the first 1,000 changed fields", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
            }
        }
    }

    private func symbol(for operation: String) -> String {
        switch operation {
        case "add": "plus.circle"
        case "remove": "minus.circle"
        default: "arrow.triangle.2.circlepath"
        }
    }

    private func color(for operation: String) -> Color {
        switch operation {
        case "add": .green
        case "remove": .red
        default: .orange
        }
    }
}
