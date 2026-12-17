import SwiftUI

/// A native, searchable-in-context substitute for K9s' terminal help page.
/// It documents actual macOS menu commands and shortcuts from
/// `WorkspaceCommandRouter.shortcutSections`, not terminal key emulation, and
/// keeps the operator's recent resource-list navigation one click away.
struct NavigationHelpView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.circle")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Navigation & Commands")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("navigationHelp.title")
                Spacer()
                Button("Done") { dismissHelp() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Closes Keyboard and Navigation Help")
                    .accessibilityIdentifier("navigationHelp.doneButton")
            }
            .padding([.top, .horizontal])
            .padding(.bottom, 10)

            Divider()

            Form {
                ForEach(WorkspaceCommandRouter.shortcutSections) { section in
                    Section {
                        ForEach(section.shortcuts) { entry in
                            helpRow(entry)
                        }
                    } header: {
                        Text(section.title)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier(section.accessibilityIdentifier)
                    }
                }

                Section {
                    if store.recentResourceNavigation.isEmpty {
                        ContentUnavailableView(
                            "No Recent Navigation",
                            systemImage: "clock.arrow.circlepath",
                            description: Text("Resource lists you open in this Kubernetes context appear here.")
                        )
                        .accessibilityIdentifier("navigationHelp.recentEmpty")
                    } else {
                        ForEach(Array(store.recentResourceNavigation.prefix(10).enumerated()), id: \.element.id) { index, entry in
                            Button {
                                Task {
                                    await store.openRecentNavigation(entry)
                                    dismissHelp()
                                }
                            } label: {
                                HStack {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.title)
                                        Text(entry.detail)
                                            .font(.caption)
                                            .foregroundStyle(secondaryTextColor)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Open recent \(entry.title)")
                            .accessibilityValue(entry.detail)
                            .accessibilityHint("Navigates to this resource list in the active Kubernetes context")
                            .accessibilityIdentifier("navigationHelp.recent.\(index)")
                        }
                    }
                } header: {
                    Text("Recent resource lists")
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("navigationHelp.section.recentNavigation")
                }

                Section {
                    Text("History is stored locally as resource identity and list scope only. It never stores Kubernetes object data, kubeconfig credentials, or cluster endpoints, and it never switches contexts automatically.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("navigationHelp.historyPrivacyNotice")
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 580, idealWidth: 660, minHeight: 520, idealHeight: 680)
        .onExitCommand { dismissHelp() }
    }

    private var secondaryTextColor: Color {
        colorSchemeContrast == .increased ? .primary : .secondary
    }

    private func dismissHelp() {
        if accessibilityReduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }

    @ViewBuilder
    private func helpRow(_ entry: WorkspaceCommandRouter.ShortcutReference) -> some View {
        LabeledContent {
            Text(entry.shortcut)
                .font(.body.monospaced())
                .foregroundStyle(secondaryTextColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(colorSchemeContrast == .increased ? 0.12 : 0.06))
                )
                .overlay {
                    if colorSchemeContrast == .increased {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                    }
                }
                .accessibilityHidden(true)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.title)
        .accessibilityValue(entry.spokenShortcut)
        .accessibilityHint("\(entry.menuPath). \(entry.detail)")
        .accessibilityIdentifier(entry.accessibilityIdentifier)
    }
}
