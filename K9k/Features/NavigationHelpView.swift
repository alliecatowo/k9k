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
    @State private var searchText = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredSections: [WorkspaceCommandRouter.ShortcutSection] {
        let query = trimmedQuery
        guard !query.isEmpty else { return WorkspaceCommandRouter.shortcutSections }
        return WorkspaceCommandRouter.shortcutSections.compactMap { section in
            let matches = section.shortcuts.filter { entry in
                entry.title.lowercased().contains(query)
                    || entry.detail.lowercased().contains(query)
                    || entry.shortcut.lowercased().contains(query)
                    || entry.spokenShortcut.lowercased().contains(query)
                    || entry.menuPath.lowercased().contains(query)
            }
            guard !matches.isEmpty else { return nil }
            return WorkspaceCommandRouter.ShortcutSection(
                id: section.id,
                title: section.title,
                accessibilityIdentifier: section.accessibilityIdentifier,
                shortcuts: matches
            )
        }
    }

    private var filteredRecentNavigation: [ResourceNavigationEntry] {
        let recent = Array(store.recentResourceNavigation.prefix(10))
        let query = trimmedQuery
        guard !query.isEmpty else { return recent }
        return recent.filter {
            $0.title.lowercased().contains(query) || $0.detail.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.circle")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(secondaryTextColor)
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

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(secondaryTextColor)
                    .accessibilityHidden(true)
                TextField("Search shortcuts and recent navigation…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search keyboard shortcuts and navigation")
                    .accessibilityIdentifier("navigationHelp.searchField")
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(secondaryTextColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear help search")
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 10)

            Divider()

            Form {
                ForEach(filteredSections) { section in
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

                if filteredSections.isEmpty && !trimmedQuery.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "No Matching Shortcuts",
                            systemImage: "magnifyingglass",
                            description: Text("No keyboard shortcut matches “\(searchText)”.")
                        )
                    }
                }

                Section {
                    if filteredRecentNavigation.isEmpty {
                        ContentUnavailableView(
                            trimmedQuery.isEmpty ? "No Recent Navigation" : "No Matching Recent Lists",
                            systemImage: "clock.arrow.circlepath",
                            description: Text(trimmedQuery.isEmpty
                                ? "Resource lists you open in this Kubernetes context appear here."
                                : "No recent resource list matches “\(searchText)”.")
                        )
                        .accessibilityIdentifier("navigationHelp.recentEmpty")
                    } else {
                        let disableRecent = !store.connectionState.isConnected || store.isSelectingContext
                        ForEach(Array(filteredRecentNavigation.enumerated()), id: \.element.id) { index, entry in
                            Button {
                                dismissHelp()
                                Task { await store.openRecentNavigation(entry) }
                            } label: {
                                HStack {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(secondaryTextColor)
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
                            .disabled(disableRecent)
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
        ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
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
