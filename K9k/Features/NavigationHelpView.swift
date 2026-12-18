import SwiftUI

/// A native, searchable-in-context substitute for K9s' terminal help page.
/// It documents actual macOS menu commands and shortcuts, not terminal key
/// emulation, and keeps the operator's recent resource-list navigation one click away.
struct NavigationHelpView: View {
    @Environment(ClusterStore.self) private var store
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Label("Navigation & Commands", systemImage: "questionmark.circle")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding([.top, .horizontal])

            Form {
                Section("Quick navigation") {
                    helpRow("Open Command Palette", shortcut: "⌘K", detail: "Search Kubernetes resources, contexts, namespaces, K9s aliases, and operational actions.")
                    helpRow("Filter Resources", shortcut: "⌘F", detail: "Focus the live table filter (press Esc to clear or exit).")
                    helpRow("Kubernetes Selectors", shortcut: "⇧⌘F", detail: "Apply server-side label and field selectors to the list and watch.")
                    helpRow("Refresh", shortcut: "⌘R", detail: "Relist the current resource or retry connection on onboarding.")
                    helpRow("Go Back / Forward", shortcut: "⌘[ / ⌘]", detail: "Move through recent resource lists within the active Kubernetes context.")
                    helpRow("New Cluster Window", shortcut: "⇧⌘N", detail: "Open another K9k workspace window.")
                }

                Section("Inspector & logs") {
                    helpRow("Toggle Inspector", shortcut: "⌥⌘I", detail: "Show or hide the detail inspector panel.")
                    helpRow("Inspector Tabs", shortcut: "⌘1 – ⌘4", detail: "Jump directly to Overview (⌘1), Events (⌘2), Raw JSON (⌘3), or Metadata (⌘4).")
                    helpRow("View Pod Logs", shortcut: "⌘L", detail: "Open live container logs for the selected Pod (use ⌘F to filter, ⌘R to reload, Esc to close).")
                }

                Section("Cluster, contexts & permissions") {
                    helpRow("Manage Contexts", shortcut: "⇧⌘C", detail: "Inspect context references and switch contexts without exposing credentials.")
                    helpRow("Choose Kubeconfig", shortcut: "⇧⌘O", detail: "Bind K9k strictly to a chosen kubeconfig file without copying credentials.")
                    helpRow("Reload Kubeconfig", shortcut: "⇧⌘R", detail: "Re-read kubeconfig from disk and re-evaluate onboarding diagnostics.")
                    helpRow("Enter Namespace", shortcut: "⌥⌘N", detail: "Scope to a specific namespace by name when cluster namespace listing is denied.")
                    helpRow("Toggle Read-only Mode", shortcut: "⌥⌘L", detail: "Block mutating operations locally and in k9k-core while keeping inspection and context switching available.")
                    helpRow("Check Access", shortcut: "⇧⌘A", detail: "Run a read-only Kubernetes SelfSubjectAccessReview for the active identity.")
                }

                Section("Recent resource lists") {
                    if store.recentResourceNavigation.isEmpty {
                        ContentUnavailableView("No Recent Navigation", systemImage: "clock.arrow.circlepath", description: Text("Resource lists you open in this Kubernetes context appear here."))
                    } else {
                        ForEach(Array(store.recentResourceNavigation.prefix(10))) { entry in
                            Button {
                                Task {
                                    await store.openRecentNavigation(entry)
                                    isPresented = false
                                }
                            } label: {
                                HStack {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.title)
                                        Text(entry.detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open recent \(entry.title), \(entry.detail)")
                        }
                    }
                }

                Section {
                    Text("History is stored locally as resource identity and list scope only. It never stores Kubernetes object data, kubeconfig credentials, or cluster endpoints, and it never switches contexts automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 640, height: 680)
    }

    @ViewBuilder
    private func helpRow(_ title: String, shortcut: String, detail: String) -> some View {
        LabeledContent {
            Text(shortcut)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
