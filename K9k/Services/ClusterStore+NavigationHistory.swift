import Foundation

extension ClusterStore {
    var currentNavigationContextKey: String? {
        guard connectionState == .ready,
              let rawName = selectedContext?.name.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty else { return nil }
        return rawName
    }

    /// Current-context history only. This avoids a Back command unexpectedly
    /// switching credentials or cluster context while an operator is working.
    var recentResourceNavigation: [ResourceNavigationEntry] {
        guard let key = currentNavigationContextKey,
              let entries = navigationHistoryByContext[key] else { return [] }
        var seen = Set<String>()
        var recent: [ResourceNavigationEntry] = []
        for entry in entries.reversed() {
            let dedupeKey = "\(entry.resourceTypeID)\u{0}\(entry.namespace)\u{0}\(entry.labelSelector)\u{0}\(entry.fieldSelector)"
            if seen.insert(dedupeKey).inserted {
                recent.append(entry)
            }
        }
        return recent
    }

    var canNavigateBack: Bool {
        guard !isSelectingContext,
              let key = currentNavigationContextKey,
              let entries = navigationHistoryByContext[key],
              let cursor = navigationCursorByContext[key],
              entries.indices.contains(cursor) else { return false }
        return cursor > 0
    }

    var canNavigateForward: Bool {
        guard !isSelectingContext,
              let key = currentNavigationContextKey,
              let entries = navigationHistoryByContext[key],
              let cursor = navigationCursorByContext[key],
              entries.indices.contains(cursor) else { return false }
        return cursor + 1 < entries.count
    }

    func savedQueries(for type: ResourceType? = nil) -> [SavedResourceQuery] {
        guard let contextName = selectedContext?.name else { return [] }
        return savedResourceQueries
            .filter { $0.contextName == contextName && (type == nil || $0.resourceTypeID == type?.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func saveSelectorQuery(named name: String, labelSelector: String, fieldSelector: String) {
        guard let type = selectedResourceType, let contextName = selectedContext?.name else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Give the saved query a name."
            return
        }
        let query = SavedResourceQuery(
            id: UUID(), name: trimmedName, contextName: contextName, resourceTypeID: type.id,
            namespace: selectedNamespace, labelSelector: labelSelector, fieldSelector: fieldSelector, createdAt: Date()
        )
        savedResourceQueries.removeAll {
            $0.contextName == query.contextName && $0.resourceTypeID == query.resourceTypeID &&
                $0.name.caseInsensitiveCompare(query.name) == .orderedSame
        }
        savedResourceQueries.append(query)
        savedResourceQueries = Array(savedResourceQueries.sorted { $0.createdAt > $1.createdAt }.prefix(savedResourceQueriesLimit))
        persistSavedResourceQueries()
    }

    func removeSavedSelectorQuery(_ query: SavedResourceQuery) {
        savedResourceQueries.removeAll { $0.id == query.id }
        persistSavedResourceQueries()
    }

    func applySavedSelectorQuery(_ query: SavedResourceQuery) async {
        guard query.contextName == selectedContext?.name,
              let type = discoveredResources.first(where: { $0.id == query.resourceTypeID }) else {
            errorMessage = "This saved query is unavailable in the active Kubernetes context."
            return
        }
        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        if query.namespace == NamespaceSelection.all || namespaces.contains(query.namespace) {
            selectedNamespace = query.namespace
        } else if NamespaceValidator.isValidDNS1123Label(query.namespace) {
            if !customNamespaces.contains(query.namespace) {
                customNamespaces.append(query.namespace)
                customNamespaces.sort()
            }
            if !namespaces.contains(query.namespace) {
                namespaces.append(query.namespace)
                namespaces = [NamespaceSelection.all] + Array(Set(namespaces.filter { $0 != NamespaceSelection.all })).sorted()
            }
            selectedNamespace = query.namespace
        } else {
            selectedNamespace = NamespaceSelection.all
        }
        labelSelector = query.labelSelector
        fieldSelector = query.fieldSelector
        selectorResourceTypeID = type.id
        selectedResources.removeAll()
        selectedResourceType = type
        isRestoringNavigation = wasRestoring
        recordNavigation(to: type)
        await loadResources()
    }

    func navigateBack() async {
        guard !isSelectingContext,
              let key = currentNavigationContextKey,
              let cursor = navigationCursorByContext[key],
              cursor > 0 else { return }
        await restoreNavigation(at: cursor - 1, in: key)
    }

    func navigateForward() async {
        guard !isSelectingContext,
              let key = currentNavigationContextKey,
              let history = navigationHistoryByContext[key],
              let cursor = navigationCursorByContext[key],
              cursor + 1 < history.count else { return }
        await restoreNavigation(at: cursor + 1, in: key)
    }

    func openRecentNavigation(_ entry: ResourceNavigationEntry) async {
        guard !isSelectingContext,
              let key = currentNavigationContextKey,
              entry.contextName == key,
              let history = navigationHistoryByContext[key],
              let index = history.lastIndex(of: entry) else { return }
        await restoreNavigation(at: index, in: key)
    }

    func setSelectedResourceTypeSilently(_ type: ResourceType?) {
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        defer { isRestoringNavigation = wasRestoring }
        selectedResourceType = type
    }

    func seedNavigationIfEmpty(for type: ResourceType) {
        guard let key = currentNavigationContextKey,
              (navigationHistoryByContext[key] ?? []).isEmpty else { return }
        recordNavigation(to: type)
    }

    func establishResourceSelectionForActiveContext(isContextSwitch: Bool) {
        guard let key = currentNavigationContextKey else { return }
        let defaultType = preferredResource(named: "pods") ?? discoveredResources.first

        if !isContextSwitch,
           let current = selectedResourceType,
           discoveredResources.contains(current) {
            activeContextsVisitedInSession.insert(key)
            seedNavigationIfEmpty(for: current)
            return
        }

        if activeContextsVisitedInSession.contains(key),
           let history = navigationHistoryByContext[key],
           let cursor = navigationCursorByContext[key],
           history.indices.contains(cursor) {
            let entry = history[cursor]
            if let restoredType = discoveredResources.first(where: { $0.id == entry.resourceTypeID }) {
                workspaceTransitionDepth += 1
                defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
                if isContextSwitch || selectedResourceType == nil {
                    if namespaces.contains(entry.namespace) {
                        selectedNamespace = entry.namespace
                    }
                    labelSelector = entry.labelSelector
                    fieldSelector = entry.fieldSelector
                    selectorResourceTypeID = restoredType.id
                }
                setSelectedResourceTypeSilently(restoredType)
                return
            }
        }

        activeContextsVisitedInSession.insert(key)
        if defaultType == nil || selectorResourceTypeID != defaultType?.id {
            labelSelector = ""
            fieldSelector = ""
            selectorResourceTypeID = nil
            selectedResources.removeAll()
        }
        setSelectedResourceTypeSilently(defaultType)
        if let defaultType {
            recordNavigation(to: defaultType)
        }
    }

    func recordNavigation(to type: ResourceType) {
        guard let key = currentNavigationContextKey else { return }
        let entry = ResourceNavigationEntry(
            resourceTypeID: type.id,
            kind: type.kind,
            resource: type.resource,
            namespace: selectedNamespace,
            labelSelector: labelSelector,
            fieldSelector: fieldSelector,
            contextName: key,
            visitedAt: .now
        )

        var history = navigationHistoryByContext[key] ?? []
        if let cursor = navigationCursorByContext[key],
           history.indices.contains(cursor),
           history[cursor].resourceTypeID == entry.resourceTypeID,
           history[cursor].namespace == entry.namespace,
           history[cursor].labelSelector == entry.labelSelector,
           history[cursor].fieldSelector == entry.fieldSelector {
            return
        }

        if let cursor = navigationCursorByContext[key], history.indices.contains(cursor) {
            history.removeSubrange((cursor + 1)..<history.count)
        }
        history.append(entry)
        if history.count > navigationHistoryLimit {
            history.removeFirst(history.count - navigationHistoryLimit)
        }
        navigationHistoryByContext[key] = history
        navigationCursorByContext[key] = history.indices.last
        persistNavigationHistory()
    }

    func restoreNavigation(at index: Int, in contextKey: String) async {
        guard currentNavigationContextKey == contextKey,
              let history = navigationHistoryByContext[contextKey],
              history.indices.contains(index) else { return }
        let entry = history[index]
        guard let target = discoveredResources.first(where: { $0.id == entry.resourceTypeID }) else {
            errorMessage = "\(entry.kind) is no longer available in this cluster's API discovery."
            return
        }
        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        if namespaces.contains(entry.namespace) {
            selectedNamespace = entry.namespace
        } else if !namespaces.contains(selectedNamespace) {
            selectedNamespace = NamespaceSelection.all
        }
        labelSelector = entry.labelSelector
        fieldSelector = entry.fieldSelector
        selectorResourceTypeID = target.id
        selectedResources.removeAll()
        deleteAccess = nil
        scaleAccess = nil
        restartAccess = nil
        rollbackAccess = nil
        execAccess = nil
        manifestAccess = nil
        relationshipGraph = nil
        selectedResourceType = target
        isRestoringNavigation = wasRestoring
        navigationCursorByContext[contextKey] = index
        await loadResources()
    }

    func resetNavigationHistoryForKubeconfigChange() {
        navigationHistoryByContext.removeAll()
        navigationCursorByContext.removeAll()
        activeContextsVisitedInSession.removeAll()
        guard canPersistPreferences else { return }
        defaults.removeObject(forKey: navigationHistoryDefaultsKey)
    }

    func loadNavigationHistory() {
        guard let data = defaults.data(forKey: navigationHistoryDefaultsKey),
              let saved = try? JSONDecoder().decode([ResourceNavigationEntry].self, from: data) else { return }
        var grouped: [String: [ResourceNavigationEntry]] = [:]
        for entry in saved {
            guard let rawContext = entry.contextName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawContext.isEmpty else { continue }
            let normalizedEntry = entry.contextName == rawContext ? entry : ResourceNavigationEntry(
                resourceTypeID: entry.resourceTypeID,
                kind: entry.kind,
                resource: entry.resource,
                namespace: entry.namespace,
                labelSelector: entry.labelSelector,
                fieldSelector: entry.fieldSelector,
                contextName: rawContext,
                visitedAt: entry.visitedAt
            )
            grouped[rawContext, default: []].append(normalizedEntry)
        }
        var bounded: [String: [ResourceNavigationEntry]] = [:]
        var cursors: [String: Int] = [:]
        for (contextName, entries) in grouped {
            let trimmed = Array(entries.suffix(navigationHistoryLimit))
            guard !trimmed.isEmpty else { continue }
            bounded[contextName] = trimmed
            cursors[contextName] = trimmed.indices.last
        }
        navigationHistoryByContext = bounded
        navigationCursorByContext = cursors
    }

    func persistNavigationHistory() {
        guard canPersistPreferences else { return }
        let flattened = navigationHistoryByContext.keys.sorted().flatMap { navigationHistoryByContext[$0] ?? [] }
        guard let data = try? JSONEncoder().encode(flattened) else { return }
        defaults.set(data, forKey: navigationHistoryDefaultsKey)
    }

    func loadSavedResourceQueries() {
        guard let data = defaults.data(forKey: savedResourceQueriesDefaultsKey),
              let saved = try? JSONDecoder().decode([SavedResourceQuery].self, from: data) else { return }
        savedResourceQueries = Array(saved.sorted { $0.createdAt > $1.createdAt }.prefix(savedResourceQueriesLimit))
    }

    func persistSavedResourceQueries() {
        guard canPersistPreferences else { return }
        guard let data = try? JSONEncoder().encode(savedResourceQueries) else { return }
        defaults.set(data, forKey: savedResourceQueriesDefaultsKey)
    }

    func pinSelectorsToCurrentResource() {
        selectorResourceTypeID = selectedResourceType?.id
        if let selectedResourceType { recordNavigation(to: selectedResourceType) }
    }

    func clearSelectors() {
        labelSelector = ""
        fieldSelector = ""
        selectorResourceTypeID = selectedResourceType?.id
        if let selectedResourceType { recordNavigation(to: selectedResourceType) }
    }
}
