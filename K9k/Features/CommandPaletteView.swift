import AppKit
import SwiftUI

enum CommandPaletteDestination: Hashable {
    case resource(ResourceType)
    case recent(ResourceNavigationEntry)
    case context(KubeContext)
    case namespace(String)
    case enterNamespace
    case manageContexts
    case chooseKubeconfig
    case reloadKubeconfig
    case toggleReadOnly
    case checkAccess
    case viewLogs
    case toggleInspector
    case back
    case forward
    case help
}

struct CommandPaletteItem: Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let destination: CommandPaletteDestination
}

/// Pure, deterministic matching engine for `CommandPaletteView` so keyboard
/// search across resources, contexts, namespaces, and operational actions can
/// be verified directly in offline tests.
enum CommandPaletteMatcher {
    static func matches(
        query: String,
        contexts: [KubeContext],
        activeContextID: String?,
        isConnected: Bool,
        namespaces: [String],
        selectedNamespace: String,
        isReadOnly: Bool,
        isPodSelected: Bool,
        canNavigateBack: Bool,
        canNavigateForward: Bool,
        recentNavigation: [ResourceNavigationEntry],
        discoveredResources: [ResourceType],
        k9sAliases: [K9sAlias],
        resolveAlias: (String) -> ResourceType?,
        isBusy: Bool = false,
        isSwitchingContext: Bool = false
    ) -> [CommandPaletteItem] {
        let normalized = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        func matchesQuery(_ fields: String...) -> Bool {
            normalized.isEmpty || fields.contains { $0.lowercased().contains(normalized) }
        }

        var commands: [CommandPaletteItem] = []
        if isPodSelected {
            commands.append(CommandPaletteItem(
                id: "cmd:logs", title: "View Pod Logs", detail: "⌘L · Live container logs",
                symbol: "doc.plaintext", destination: .viewLogs
            ))
        }
        if canNavigateBack {
            commands.append(CommandPaletteItem(
                id: "cmd:back", title: "Go Back", detail: "⌘[ · Previous resource list",
                symbol: "chevron.left", destination: .back
            ))
        }
        if canNavigateForward {
            commands.append(CommandPaletteItem(
                id: "cmd:forward", title: "Go Forward", detail: "⌘] · Next resource list",
                symbol: "chevron.right", destination: .forward
            ))
        }
        if isConnected {
            commands.append(CommandPaletteItem(
                id: "cmd:enter-ns", title: "Enter Namespace…", detail: "⌥⌘N · Scope to a specific namespace",
                symbol: "folder.badge.plus", destination: .enterNamespace
            ))
            commands.append(CommandPaletteItem(
                id: "cmd:access-check", title: "Check Access…", detail: "⇧⌘A · SelfSubjectAccessReview",
                symbol: "checkmark.shield", destination: .checkAccess
            ))
        }
        commands.append(CommandPaletteItem(
            id: "cmd:read-only",
            title: isReadOnly ? "Disable Read-only Mode" : "Enable Read-only Mode",
            detail: "⌥⌘L · Currently \(isReadOnly ? "Read-only" : "Writable")",
            symbol: isReadOnly ? "lock.open" : "lock.fill",
            destination: .toggleReadOnly
        ))
        if !contexts.isEmpty {
            commands.append(CommandPaletteItem(
                id: "cmd:manage-contexts", title: "Manage Contexts…", detail: "⇧⌘C · Inspect & switch kubeconfig contexts",
                symbol: "server.rack", destination: .manageContexts
            ))
        }
        if !isBusy {
            commands.append(CommandPaletteItem(
                id: "cmd:choose-kubeconfig", title: "Choose Kubeconfig…", detail: "⇧⌘O · Open a kubeconfig file",
                symbol: "folder", destination: .chooseKubeconfig
            ))
            commands.append(CommandPaletteItem(
                id: "cmd:reload-kubeconfig", title: "Reload Kubeconfig", detail: "⇧⌘R · Re-read active kubeconfig",
                symbol: "arrow.clockwise", destination: .reloadKubeconfig
            ))
        }
        commands.append(CommandPaletteItem(
            id: "cmd:toggle-inspector", title: "Toggle Inspector", detail: "⌥⌘I · Show or hide detail inspector",
            symbol: "sidebar.right", destination: .toggleInspector
        ))
        commands.append(CommandPaletteItem(
            id: "cmd:help", title: "Keyboard & Navigation Help", detail: "⌘? · K9k shortcut reference",
            symbol: "questionmark.circle", destination: .help
        ))

        let filteredCommands = commands.filter { matchesQuery($0.title, $0.detail) }

        let selectableContexts = isSwitchingContext ? [] : contexts
        let contextItems: [CommandPaletteItem] = selectableContexts.compactMap { context in
            let status = (isConnected && context.id == activeContextID) ? "Active context" : "Switch context"
            guard matchesQuery("context", context.name, context.cluster, status) else { return nil }
            return CommandPaletteItem(
                id: "ctx:\(context.id)",
                title: "Context: \(context.name)",
                detail: "\(status) · \(context.cluster)",
                symbol: "server.rack",
                destination: .context(context)
            )
        }

        let namespaceItems: [CommandPaletteItem] = (isConnected && !normalized.isEmpty) ? namespaces.compactMap { ns in
            let detail = ns == selectedNamespace ? "Current namespace" : "Switch namespace scope"
            guard matchesQuery("namespace", ns, detail) else { return nil }
            return CommandPaletteItem(
                id: "ns:\(ns)",
                title: "Namespace: \(ns)",
                detail: detail,
                symbol: "square.stack.3d.up",
                destination: .namespace(ns)
            )
        } : []

        let recentItems = recentNavigation.compactMap { entry -> CommandPaletteItem? in
            guard discoveredResources.contains(where: { $0.id == entry.resourceTypeID }) else { return nil }
            guard matchesQuery("recent", entry.title, entry.detail) else { return nil }
            return CommandPaletteItem(
                id: "recent:\(entry.id)",
                title: "Recent: \(entry.title)",
                detail: entry.detail,
                symbol: "clock.arrow.circlepath",
                destination: .recent(entry)
            )
        }

        let aliasItems = k9sAliases.compactMap { alias -> CommandPaletteItem? in
            guard matchesQuery(alias.name, alias.target),
                  let type = resolveAlias(alias.name) else { return nil }
            return CommandPaletteItem(
                id: "alias:\(alias.name)",
                title: alias.name,
                detail: "K9s alias → \(alias.target)",
                symbol: "arrowshape.turn.up.right",
                destination: .resource(type)
            )
        }

        let rankedResources: [(score: Int, item: CommandPaletteItem)] = discoveredResources.compactMap { type in
            let kindLower = type.kind.lowercased()
            let resourceLower = type.resource.lowercased()
            let gvrLower = type.gvr.lowercased()
            let shortLowers = type.shortNames.map { $0.lowercased() }
            let shortNames = type.shortNames.joined(separator: ", ")

            let score: Int
            if normalized.isEmpty {
                score = 0
            } else if kindLower == normalized || resourceLower == normalized || shortLowers.contains(normalized) {
                score = 0
            } else if kindLower.hasPrefix(normalized) || resourceLower.hasPrefix(normalized) || shortLowers.contains(where: { $0.hasPrefix(normalized) }) {
                score = 1
            } else if kindLower.contains(normalized) || resourceLower.contains(normalized) || gvrLower.contains(normalized) || shortLowers.contains(where: { $0.contains(normalized) }) {
                score = 2
            } else {
                return nil
            }
            let item = CommandPaletteItem(
                id: "res:\(type.id)",
                title: type.kind,
                detail: shortNames.isEmpty ? type.gvr : shortNames,
                symbol: "cube",
                destination: .resource(type)
            )
            return (score, item)
        }

        let resourceItems: [CommandPaletteItem] = normalized.isEmpty
            ? rankedResources.map(\.item)
            : rankedResources
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score < rhs.score }
                    return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
                }
                .map(\.item)

        if normalized.isEmpty {
            let budgeted = Array(filteredCommands.prefix(6))
                + Array(recentItems.prefix(4))
                + Array(contextItems.prefix(4))
                + Array(aliasItems.prefix(4))
                + Array(resourceItems.prefix(16))
            return Array(budgeted.prefix(32))
        }

        let combined = resourceItems + aliasItems + contextItems + namespaceItems + filteredCommands + recentItems
        return Array(combined.prefix(24))
    }
}

struct CommandPaletteView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Binding var isPresented: Bool
    @State private var query = ""
    @State private var highlightedItemID: CommandPaletteItem.ID?
    @State private var hoveredItemID: CommandPaletteItem.ID?
    @State private var hasCommitted = false
    @FocusState private var queryIsFocused: Bool

    private func computeMatches() -> [CommandPaletteItem] {
        CommandPaletteMatcher.matches(
            query: query,
            contexts: store.contexts,
            activeContextID: store.selectedContext?.id,
            isConnected: store.connectionState.isConnected,
            namespaces: store.orderedNamespaces,
            selectedNamespace: store.selectedNamespace,
            isReadOnly: store.isReadOnly,
            isPodSelected: store.isSelectedResourcePod,
            canNavigateBack: store.canNavigateBack,
            canNavigateForward: store.canNavigateForward,
            recentNavigation: store.recentResourceNavigation,
            discoveredResources: store.discoveredResources,
            k9sAliases: store.k9sAliases,
            resolveAlias: { store.resourceType(forK9sAlias: $0) },
            isBusy: store.isLoading || store.isSelectingContext,
            isSwitchingContext: store.isSelectingContext
        )
    }

    var body: some View {
        let currentMatches = computeMatches()
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.body)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    .accessibilityHidden(true)
                TextField("Go to a resource, context, namespace, or action", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3)
                    .focused($queryIsFocused)
                    .onSubmit { chooseHighlightedOrFirst(in: currentMatches) }
                    .accessibilityLabel("Command Palette Search")
                    .accessibilityHint("Type to filter resources, contexts, namespaces, and commands. Use Up and Down Arrow to select a result, then Return to open it.")
                    .accessibilityIdentifier("commandPalette.searchField")
                if !query.isEmpty {
                    Button {
                        query = ""
                        queryIsFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if currentMatches.isEmpty {
                            ContentUnavailableView(
                                "No Matching Commands",
                                systemImage: "magnifyingglass",
                                description: Text("No resource, context, namespace, or action matches “\(query)”.")
                            )
                            .frame(maxWidth: .infinity, minHeight: 280)
                        } else {
                            ForEach(currentMatches) { item in
                                let isHighlighted = highlightedItemID == item.id
                                let isHovered = hoveredItemID == item.id && !isHighlighted
                                let selectionTextColor = Color(nsColor: .alternateSelectedControlTextColor)
                                Button {
                                    choose(item)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: item.symbol)
                                            .foregroundStyle(isHighlighted ? selectionTextColor : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                                            .frame(width: 18)
                                            .accessibilityHidden(true)
                                        Text(item.title)
                                            .fontWeight(isHighlighted ? .medium : .regular)
                                            .foregroundStyle(isHighlighted ? selectionTextColor : Color.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 12)
                                        Text(item.detail)
                                            .font(.caption)
                                            .monospacedDigit()
                                            .foregroundStyle(
                                                isHighlighted
                                                    ? selectionTextColor.opacity(colorSchemeContrast == .increased ? 1 : 0.88)
                                                    : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
                                            )
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.plain)
                                .background {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(
                                            isHighlighted
                                                ? Color(nsColor: .selectedContentBackgroundColor)
                                                : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                                        )
                                }
                                .overlay {
                                    if isHighlighted && colorSchemeContrast == .increased {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(selectionTextColor.opacity(0.55), lineWidth: 1)
                                    }
                                }
                                .onHover { hovering in
                                    hoveredItemID = hovering ? item.id : (hoveredItemID == item.id ? nil : hoveredItemID)
                                }
                                .id(item.id)
                                .accessibilityLabel(item.title)
                                .accessibilityValue(item.detail)
                                .accessibilityHint("Press Return to open")
                                .accessibilityAddTraits(isHighlighted ? .isSelected : .isButton)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Command Palette Results")
                }
                .frame(height: 300)
                .onChange(of: highlightedItemID) { _, id in
                    guard let id else { return }
                    proxy.scrollTo(id)
                }
            }

            Divider()

            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    Text("↑↓ Select")
                    Text("↩ Open")
                    Text("Esc Close")
                }
                .accessibilityHidden(true)
                Spacer()
                Text("\(currentMatches.count) result\(currentMatches.count == 1 ? "" : "s")")
                    .monospacedDigit()
                    .accessibilityLabel("\(currentMatches.count) matching result\(currentMatches.count == 1 ? "" : "s")")
            }
            .font(.caption)
            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
        }
        .padding(16)
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 640)
        .background(WindowBackgroundShapeStyle.windowBackground)
        .onAppear {
            hasCommitted = false
            queryIsFocused = true
            highlightedItemID = currentMatches.first?.id
        }
        .onChange(of: query) { _, _ in
            highlightedItemID = computeMatches().first?.id
        }
        .onChange(of: currentMatches.map(\.id)) { _, ids in
            if highlightedItemID == nil || !ids.contains(highlightedItemID ?? "") { highlightedItemID = ids.first }
        }
        .onKeyPress(.downArrow) {
            moveHighlight(by: 1, in: currentMatches)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveHighlight(by: -1, in: currentMatches)
            return .handled
        }
        .onKeyPress(.escape) {
            isPresented = false
            return .handled
        }
    }

    private func chooseHighlightedOrFirst(in items: [CommandPaletteItem]) {
        guard isPresented, !hasCommitted else { return }
        if let item = items.first(where: { $0.id == highlightedItemID }) ?? items.first {
            choose(item)
        }
    }

    private func moveHighlight(by offset: Int, in items: [CommandPaletteItem]) {
        guard !items.isEmpty else { return }
        guard let current = highlightedItemID, let currentIndex = items.firstIndex(where: { $0.id == current }) else {
            highlightedItemID = items.first?.id
            return
        }
        let nextIndex = (currentIndex + offset + items.count) % items.count
        highlightedItemID = items[nextIndex].id
    }

    private func choose(_ item: CommandPaletteItem) {
        guard !hasCommitted else { return }
        hasCommitted = true
        switch item.destination {
        case let .resource(type):
            store.selectResourceType(type)
            isPresented = false
        case let .recent(entry):
            Task { await store.openRecentNavigation(entry) }
            isPresented = false
        case let .context(context):
            if !(store.connectionState == .ready && store.selectedContext?.id == context.id) {
                Task { await store.selectContext(context) }
            }
            isPresented = false
        case let .namespace(namespace):
            if store.connectionState.isConnected {
                store.selectedNamespace = namespace
            }
            isPresented = false
        case .enterNamespace:
            isPresented = false
            commandRouter.send(.openCustomNamespace)
        case .manageContexts:
            isPresented = false
            commandRouter.send(.openContextManager)
        case .chooseKubeconfig:
            isPresented = false
            commandRouter.send(.chooseKubeconfig)
        case .reloadKubeconfig:
            Task { await store.reloadKubeconfig() }
            isPresented = false
        case .toggleReadOnly:
            store.isReadOnly.toggle()
            isPresented = false
        case .checkAccess:
            isPresented = false
            commandRouter.send(.openAccessCheck)
        case .viewLogs:
            isPresented = false
            commandRouter.send(.openLogs)
        case .toggleInspector:
            isPresented = false
            commandRouter.send(.toggleInspector)
        case .back:
            Task { await store.navigateBack() }
            isPresented = false
        case .forward:
            Task { await store.navigateForward() }
            isPresented = false
        case .help:
            isPresented = false
            commandRouter.send(.openNavigationHelp)
        }
    }
}
