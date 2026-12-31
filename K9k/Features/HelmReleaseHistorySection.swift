import SwiftUI

/// A native revision timeline for the Helm Secret currently being inspected.
/// Shares `ClusterStore`'s helper client so Helm sheets never multiply
/// `k9k-core` subprocesses, and resets cleanly whenever the selected release changes.
struct HelmReleaseHistorySection: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let release: String
    let namespace: String

    @State private var history: HelmReleaseHistory?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedRevision: HelmReleaseRevision?
    @State private var loadGeneration = 0
    @State private var loadTask: Task<Void, Never>?

    private var targetKey: String { "\(namespace)/\(release)" }

    var body: some View {
        Section("Helm History") {
            if isLoading && history == nil {
                LabeledContent("Revisions") { ProgressView().controlSize(.small) }
            } else if let history {
                if history.revisions.isEmpty {
                    Text("No Helm storage revisions were found for this release.")
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                } else {
                    ForEach(history.revisions) { revision in
                        Button {
                            selectedRevision = revision
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(revision.revision == 0 ? "Revision unknown" : "Revision \(revision.revision)")
                                    .fontWeight(.medium)
                                Text(revision.status.capitalized)
                                    .font(.caption)
                                    .foregroundStyle(statusColor(revision.status))
                                Spacer(minLength: 8)
                                Text(revision.age.isEmpty ? revision.createdAt.formatted(date: .abbreviated, time: .shortened) : revision.age)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                                    .accessibilityHidden(true)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(revision.revision == 0)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Inspect Helm \(release), revision \(revision.revision == 0 ? "unknown" : String(revision.revision)), \(revision.status)")
                        .accessibilityHint(revision.revision == 0
                            ? "This legacy storage object has no usable revision number"
                            : "Opens Helm release inspection and lifecycle actions")
                    }
                }
                if history.truncated {
                    Text("Showing the newest \(history.revisions.count) of \(history.total) stored revisions.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Text("Select a revision to inspect metadata or run lifecycle actions. Manifests, notes, and values require an explicit sensitive-content acknowledgement.")
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            } else if let errorMessage {
                LabeledContent("History", value: "Unavailable")
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    .textSelection(.enabled)
                Button("Try Again") { startLoad() }
            } else {
                Button("Load Helm History") { startLoad() }
                    .accessibilityHint("Loads bounded Helm storage metadata for this release")
            }
        }
        .onChange(of: targetKey) { _, _ in
            loadTask?.cancel()
            loadGeneration &+= 1
            history = nil
            errorMessage = nil
            selectedRevision = nil
            isLoading = false
        }
        .onDisappear {
            loadTask?.cancel()
            loadGeneration &+= 1
        }
        .sheet(item: $selectedRevision) { revision in
            HelmReleaseInspectionView(
                release: release,
                namespace: namespace,
                revision: revision,
                currentRevision: history?.revisions.first(where: { $0.revision > 0 }),
                onMutated: { startLoad() }
            )
        }
    }

    private func startLoad() {
        loadTask?.cancel()
        loadGeneration &+= 1
        let expectedGeneration = loadGeneration
        let ns = namespace
        let rel = release
        loadTask = Task {
            await load(namespace: ns, release: rel, generation: expectedGeneration)
        }
    }

    private func load(namespace: String, release: String, generation: Int) async {
        isLoading = true
        errorMessage = nil
        defer {
            if generation == loadGeneration {
                isLoading = false
            }
        }
        do {
            let loaded = try await store.fetchHelmHistory(namespace: namespace, release: release)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            history = loaded
        } catch is CancellationError {
            return
        } catch let error as CoreError where error.code == "helperStopped" {
            return
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            history = nil
            errorMessage = "K9k could not load Helm history: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "deployed": .green
        case "failed", "uninstalling": .red
        case "pending-install", "pending-upgrade", "pending-rollback": .orange
        default: ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
        }
    }
}
