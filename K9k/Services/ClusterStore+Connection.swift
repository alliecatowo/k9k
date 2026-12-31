import Foundation

extension ClusterStore {
    var orderedNamespaces: [String] {
        let favorites = favoriteNamespaces.filter { namespaces.contains($0) }
        let remaining = namespaces.filter { $0 != NamespaceSelection.all && !favorites.contains($0) }.sorted()
        return [NamespaceSelection.all] + favorites + remaining
    }

    var suggestedRecoveryNamespace: String? {
        if let ctxNS = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines), !ctxNS.isEmpty {
            return ctxNS
        }
        if let custom = customNamespaces.first, !custom.isEmpty { return custom }
        if let fav = favoriteNamespaces.first, !fav.isEmpty { return fav }
        return "default"
    }

    func openAccessCheck(prefill: AccessCheckPrefill) {
        accessCheckPrefill = prefill
    }

    func clearAccessCheckPrefill() {
        accessCheckPrefill = nil
    }

    @discardableResult
    func addCustomNamespace(_ rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NamespaceValidator.isValidDNS1123Label(trimmed) else {
            errorMessage = "Namespace “\(trimmed)” is not a valid DNS-1123 label (lowercase letters, digits, and hyphens, 1–63 characters)."
            return false
        }
        if !customNamespaces.contains(trimmed) {
            customNamespaces.append(trimmed)
            customNamespaces.sort()
        }
        if !namespaces.contains(trimmed) {
            namespaces.append(trimmed)
            namespaces = [NamespaceSelection.all] + Array(Set(namespaces.filter { $0 != NamespaceSelection.all })).sorted()
        }
        selectedNamespace = trimmed
        return true
    }

    func toggleFavoriteNamespace(_ namespace: String) {
        guard namespace != NamespaceSelection.all else { return }
        if let index = favoriteNamespaces.firstIndex(of: namespace) { favoriteNamespaces.remove(at: index) }
        else { favoriteNamespaces.append(namespace); favoriteNamespaces.sort() }
    }

    /// Runs initial connection once per store lifecycle so opening additional
    /// cluster windows (`⇧⌘N`) attaches to the live workspace without tearing
    /// down an existing window's active connection or watch.
    func connectIfNeeded() async {
        guard !hasAttemptedInitialConnect else { return }
        hasAttemptedInitialConnect = true
        await connect()
    }

    func connect() async {
        guard !isShutDown && !Task.isCancelled && !isSelectingContext else { return }
        hasAttemptedInitialConnect = true
        isSelectingContext = true
        defer { isSelectingContext = false }
        contextGeneration &+= 1
        contextSessionGeneration &+= 1
        let generation = contextGeneration
        await connectLocked(generation: generation)
    }

    /// Caller must hold `isSelectingContext` and supply the current `contextGeneration`.
    func connectLocked(generation: Int) async {
        guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
        hasAttemptedInitialConnect = true
        isLoading = true
        workspaceTransitionDepth += 1
        connectionState = .connecting
        connectionDiagnostic = nil
        contextSelectionError = nil
        namespaceDiagnostic = nil
        resourceListDiagnostic = nil
        watchDiagnostic = nil
        defer {
            workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1)
            isLoading = false
        }
        do {
            await synchronizeReadOnlyPolicy()
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            if !hasAppliedInitialKubeconfigPath {
                hasAppliedInitialKubeconfigPath = true
                if explicitKubeconfigPath == nil, let initialPath = runtimeConfiguration.initialKubeconfigPath {
                    if runtimeConfiguration.isPathPermitted(initialPath) {
                        explicitKubeconfigPath = initialPath
                        _ = try await client.request("kubeconfig.reload", parameters: .object(["path": .string(initialPath)]))
                        guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
                    } else if !AppRuntimeConfiguration.isPathStructurallyValid(initialPath) {
                        contextSelectionError = "The configured kubeconfig path is invalid."
                    } else {
                        contextSelectionError = "Disposable-only mode prohibits kubeconfig paths inside ~/.kube."
                    }
                }
            }
            let status = try decode((try await client.request("kubeconfig.status")).result, as: KubeconfigStatus.self)
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            kubeconfigStatus = status
            if status.state != "invalid" {
                let loadedContexts = (try? decodeArray((try await client.request("context.list")).result, as: KubeContext.self)) ?? []
                guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
                contexts = loadedContexts
            } else {
                contexts = []
            }
            await loadK9sConfig(refreshResources: false)
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }

            switch status.state {
            case "missing", "empty":
                clearConnectedWorkspaceState()
                connectionState = .needsKubeconfig
                return
            case "invalid":
                clearConnectedWorkspaceState()
                connectionState = .invalidKubeconfig
                return
            case "no_current_context":
                clearConnectedWorkspaceState()
                connectionState = .needsContextSelection
                return
            case "invalid_current_context":
                clearConnectedWorkspaceState()
                connectionState = .invalidContext
                return
            case "ready":
                let previousContextName = selectedContext?.name
                let activeName = status.activeContext ?? ""
                selectedContext = contexts.first(where: { $0.name == activeName }) ?? contexts.first(where: \.active)
                CoreClient.setApplicationSelectedContext(selectedContext?.name)
                let isContextSwitch = selectedContext?.name != previousContextName
                if previousContextName != nil && isContextSwitch {
                    invalidateSelectionAndBackgroundWork()
                    selectedResources.removeAll()
                    customNamespaces = []
                    searchText = ""
                    labelSelector = ""
                    fieldSelector = ""
                    selectorResourceTypeID = nil
                    namespaces = [NamespaceSelection.all]
                    let contextDefault = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    selectedNamespace = contextDefault.isEmpty ? NamespaceSelection.all : contextDefault
                }
                await loadClusterAfterContextReady(
                    preferContextDefaultNamespace: true,
                    isContextSwitch: isContextSwitch,
                    generation: generation
                )
            default:
                clearConnectedWorkspaceState()
                connectionState = .invalidKubeconfig
            }
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            clearConnectedWorkspaceState()
            connectionDiagnostic = OperationalDiagnostic.forDiscovery(error, contextName: selectedContext?.name)
            connectionState = workspaceState(for: connectionDiagnostic?.category ?? .unknown)
        }
    }

    func reloadKubeconfig(path: String? = nil, useDefault: Bool = false) async {
        guard !isShutDown && !Task.isCancelled else { return }
        guard !isSelectingContext else { return }
        let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExplicitPath = trimmedPath?.isEmpty == false
        if runtimeConfiguration.isDisposableOnly {
            if useDefault {
                contextSelectionError = "Disposable-only mode prohibits falling back to ~/.kube/config."
                if connectionState == .ready { errorMessage = contextSelectionError }
                return
            }
            if let cleaned = trimmedPath, !cleaned.isEmpty,
               !runtimeConfiguration.isPathPermitted(cleaned) {
                contextSelectionError = AppRuntimeConfiguration.isPathStructurallyValid(cleaned)
                    ? "Disposable-only mode prohibits kubeconfig paths inside ~/.kube."
                    : "The configured kubeconfig path is invalid."
                if connectionState == .ready { errorMessage = contextSelectionError }
                return
            }
        }
        isSelectingContext = true
        workspaceTransitionDepth += 1
        defer {
            workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1)
            isSelectingContext = false
        }
        isReloadingKubeconfig = true
        kubeconfigReloadCount &+= 1
        defer { isReloadingKubeconfig = false }
        isLoading = true
        defer { isLoading = false }
        contextSelectionError = nil
        contextGeneration &+= 1
        contextSessionGeneration &+= 1
        let generation = contextGeneration
        do {
            await closeStreamsForContextChange()
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            invalidateSelectionAndBackgroundWork()
            var params: [String: JSONValue] = [:]
            if let cleaned = trimmedPath, !cleaned.isEmpty {
                params["path"] = .string(cleaned)
            } else if useDefault {
                params["useDefault"] = .bool(true)
            } else if let existing = explicitKubeconfigPath, !existing.isEmpty {
                params["path"] = .string(existing)
            }
            kubeconfigStatus = try decode((try await client.request("kubeconfig.reload", parameters: .object(params))).result, as: KubeconfigStatus.self)
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            if let cleaned = trimmedPath, !cleaned.isEmpty {
                explicitKubeconfigPath = cleaned
                hasAppliedInitialKubeconfigPath = true
            } else if useDefault {
                explicitKubeconfigPath = nil
                hasAppliedInitialKubeconfigPath = true
            }
            if hasExplicitPath || useDefault {
                selectedResources.removeAll()
                customNamespaces = []
                searchText = ""
                labelSelector = ""
                fieldSelector = ""
                selectorResourceTypeID = nil
                namespaces = [NamespaceSelection.all]
                selectedNamespace = NamespaceSelection.all
                setSelectedResourceTypeSilently(nil)
                resetNavigationHistoryForKubeconfigChange()
            }
            await connectLocked(generation: generation)
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            if connectionState == .ready {
                errorMessage = error.localizedDescription
                if selectedResourceType != nil {
                    await loadResources()
                }
            } else {
                contextSelectionError = error.localizedDescription
            }
        }
    }

    func clearConnectedWorkspaceState() {
        contextSessionGeneration &+= 1
        selectedContext = nil
        CoreClient.setApplicationSelectedContext(nil)
        discoveredResources = []
        discoveryWarnings = []
        setSelectedResourceTypeSilently(nil)
        selectedResources.removeAll()
        namespaces = [NamespaceSelection.all]
        customNamespaces = []
        searchText = ""
        labelSelector = ""
        fieldSelector = ""
        selectorResourceTypeID = nil
        beginResourceSnapshot()
        invalidateSelectionAndBackgroundWork()
    }

    func invalidateSelectionAndBackgroundWork() {
        watchHydrationTask?.cancel()
        watchHydrationTask = nil
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        hydrationGeneration &+= 1
        eventsGeneration &+= 1
        resourceMetricsGeneration &+= 1
        rolloutHistoryGeneration &+= 1
        deleteAccessGeneration &+= 1
        scaleAccessGeneration &+= 1
        restartAccessGeneration &+= 1
        rollbackAccessGeneration &+= 1
        cronJobTriggerAccessGeneration &+= 1
        nodePatchAccessGeneration &+= 1
        nodeDrainAccessGeneration &+= 1
        nodeShellAccessGeneration &+= 1
        execAccessGeneration &+= 1
        attachAccessGeneration &+= 1
        debugAccessGeneration &+= 1
        manifestAccessGeneration &+= 1
        relationshipLoadGeneration &+= 1
        logGeneration &+= 1

        isHydratingSelectedResource = false
        selectedResourceHydrationDiagnostic = nil
        events = []
        eventsDiagnostic = nil
        resourceMetrics = nil
        metricsDiagnostic = nil
        isLoadingMetrics = false
        rolloutHistory = nil
        rolloutHistoryResourceID = nil
        isLoadingRolloutHistory = false
        rolloutDiagnostic = nil
        rolloutRollbackDiagnostic = nil
        deleteAccess = nil
        isCheckingDeleteAccess = false
        scaleAccess = nil
        isCheckingScaleAccess = false
        restartAccess = nil
        isCheckingRestartAccess = false
        rollbackAccess = nil
        isCheckingRollbackAccess = false
        cronJobTriggerAccess = nil
        nodePatchAccess = nil
        nodeDrainAccess = nil
        nodeShellAccess = nil
        execAccess = nil
        isCheckingExecAccess = false
        attachAccess = nil
        debugAccess = nil
        manifestAccess = nil
        isCheckingManifestAccess = false
        relationshipGraph = nil
        isLoadingRelationships = false
        pulseNodeMetrics = []
        pulsePodMetrics = []
        pulseMetricsDiagnostics = []
        pulseMetricsUnavailableMessage = nil
        isLoadingPulseMetrics = false
    }

    func workspaceState(for category: CoreErrorCategory) -> WorkspaceConnectionState {
        switch category {
        case .unauthorized: .authenticationFailed
        case .forbidden: .accessDenied
        case .kubeconfigMissing: .needsKubeconfig
        case .kubeconfigInvalid: .invalidKubeconfig
        case .contextNotSelected: .needsContextSelection
        case .contextInvalid: .invalidContext
        default: .unreachable
        }
    }

    func loadClusterAfterContextReady(preferContextDefaultNamespace: Bool, isContextSwitch: Bool = true, generation: Int) async {
        guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
        do {
            let envelope = try await client.request("discovery.list", parameters: .object(["includeWarnings": .bool(true)]))
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            if let wrapped = try? decode(envelope.result, as: DiscoveryResult.self) {
                discoveredResources = wrapped.resources
                discoveryWarnings = wrapped.warnings
            } else {
                discoveredResources = try decodeArray(envelope.result, as: ResourceType.self)
                discoveryWarnings = []
            }
            connectionDiagnostic = nil
            connectionState = .ready
            await loadNamespaces(preferContextDefault: preferContextDefaultNamespace)
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            establishResourceSelectionForActiveContext(isContextSwitch: isContextSwitch)
            await loadResources()
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            discoveredResources = []
            discoveryWarnings = []
            setSelectedResourceTypeSilently(nil)
            selectedResources.removeAll()
            beginResourceSnapshot()
            let diagnostic = OperationalDiagnostic.forDiscovery(error, contextName: selectedContext?.name)
            connectionDiagnostic = diagnostic
            connectionState = workspaceState(for: diagnostic.category)
        }
    }

    /// UI disabling is useful feedback, but it is not a safety boundary. The
    /// helper owns the authoritative policy for its lifetime and rejects
    /// protected requests before they reach a Kubernetes client.
    func synchronizeReadOnlyPolicy() async {
        guard !isShutDown && !Task.isCancelled else { return }
        do {
            try await client.synchronizeApplicationReadOnlyPolicy()
        } catch {
            guard !isShutDown && !Task.isCancelled else { return }
            errorMessage = "K9k could not synchronize read-only safety: \(error.localizedDescription)"
        }
    }

    func selectContext(_ context: KubeContext) async {
        guard !isShutDown && !Task.isCancelled else { return }
        let reloadCount = kubeconfigReloadCount
        nextContextSelectionTicket &+= 1
        let ticket = nextContextSelectionTicket
        waitingContextSelections.append(ticket)
        defer { waitingContextSelections.removeAll { $0 == ticket } }
        while !isReloadingKubeconfig && (isSelectingContext || waitingContextSelections.last != ticket) {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil,
                  !isShutDown, waitingContextSelections.contains(ticket) else { return }
        }
        waitingContextSelections.removeAll()
        guard !isReloadingKubeconfig, reloadCount == kubeconfigReloadCount else {
            errorMessage = "Context “\(context.name)” was not selected because the kubeconfig was reloading. Choose it again."
            return
        }
        isSelectingContext = true
        workspaceTransitionDepth += 1
        defer {
            workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1)
            isSelectingContext = false
        }
        isLoading = true
        defer { isLoading = false }
        contextSelectionError = nil
        contextGeneration &+= 1
        contextSessionGeneration &+= 1
        let generation = contextGeneration
        do {
            await closeStreamsForContextChange()
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            invalidateSelectionAndBackgroundWork()
            connectionDiagnostic = nil
            namespaceDiagnostic = nil
            resourceListDiagnostic = nil
            watchDiagnostic = nil
            _ = try await client.request("context.select", parameters: .object(["name": .string(context.name)]))
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            selectedContext = context
            CoreClient.setApplicationSelectedContext(context.name)
            contexts = contexts.map { KubeContext(name: $0.name, cluster: $0.cluster, user: $0.user, namespace: $0.namespace, active: $0.id == context.id) }
            if let status = try? decode((try await client.request("kubeconfig.status")).result, as: KubeconfigStatus.self) {
                guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
                kubeconfigStatus = status
            }
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            selectedResources.removeAll()
            customNamespaces = []
            searchText = ""
            labelSelector = ""
            fieldSelector = ""
            selectorResourceTypeID = nil
            namespaces = [NamespaceSelection.all]
            let contextDefault = context.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            selectedNamespace = contextDefault.isEmpty ? NamespaceSelection.all : contextDefault
            await loadClusterAfterContextReady(preferContextDefaultNamespace: true, isContextSwitch: true, generation: generation)
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            let selectionError = error.localizedDescription
            await restoreContextAfterSelectionFailure(generation: generation)
            if !isShutDown && !Task.isCancelled, generation == contextGeneration {
                let message = "Could not connect to context “\(context.name)”: \(selectionError)"
                if connectionState == .ready {
                    errorMessage = message
                } else {
                    contextSelectionError = message
                }
            }
        }
    }

    func restoreContextAfterSelectionFailure(generation: Int) async {
        do {
            let status = try decode((try await client.request("kubeconfig.status")).result, as: KubeconfigStatus.self)
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            kubeconfigStatus = status
            let refreshedContexts = (try? decodeArray((try await client.request("context.list")).result, as: KubeContext.self)) ?? []
            guard !isShutDown && !Task.isCancelled, generation == contextGeneration else { return }
            contexts = refreshedContexts
            guard status.state == "ready", let activeName = status.activeContext, !activeName.isEmpty else {
                clearConnectedWorkspaceState()
                switch status.state {
                case "missing", "empty": connectionState = .needsKubeconfig
                case "invalid": connectionState = .invalidKubeconfig
                case "no_current_context": connectionState = .needsContextSelection
                default: connectionState = .invalidContext
                }
                return
            }
            selectedContext = refreshedContexts.first(where: { $0.name == activeName }) ?? refreshedContexts.first(where: \.active)
            CoreClient.setApplicationSelectedContext(selectedContext?.name)
            await loadClusterAfterContextReady(preferContextDefaultNamespace: false, isContextSwitch: false, generation: generation)
        } catch {
            // The original select error is the actionable failure.
        }
    }

    /// Retrieves structural kubeconfig references only. The helper does not
    /// send the cluster server, certificate data, tokens, exec auth, or any
    /// other credential material over IPC.
    /// Silent inspection helper returning `Result` so background pre-inspection
    /// never triggers parent error alerts.
    func inspectKubeconfigContextResult(_ context: KubeContext) async -> Result<KubeconfigContextInspection, Error> {
        do {
            let inspection = try decode((try await client.request("context.inspect", parameters: .object([
                "name": .string(context.name),
            ])).result), as: KubeconfigContextInspection.self)
            return .success(inspection)
        } catch {
            return .failure(error)
        }
    }

    func inspectKubeconfigContext(_ context: KubeContext) async -> KubeconfigContextInspection? {
        switch await inspectKubeconfigContextResult(context) {
        case .success(let inspection):
            return inspection
        case .failure(let error):
            errorMessage = "Kubeconfig reference inspection failed: \(error.localizedDescription)"
            return nil
        }
    }

    func updateActiveContextNamespace(_ namespace: String) async -> Bool {
        guard let context = selectedContext else { return false }
        do {
            _ = try await client.request("context.update", parameters: .object([
                "name": .string(context.name), "namespace": .string(namespace), "confirm": .bool(true)
            ]))
            contexts = contexts.map {
                KubeContext(name: $0.name, cluster: $0.cluster, user: $0.user, namespace: $0.id == context.id ? namespace : $0.namespace, active: $0.active)
            }
            selectedContext = contexts.first(where: { $0.id == context.id })
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func renameKubeContext(_ context: KubeContext, to newName: String) async -> Bool {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != context.name else { return false }
        do {
            _ = try await client.request("context.rename", parameters: .object([
                "name": .string(context.name), "newName": .string(name), "confirm": .bool(true),
            ]))
            let oldName = context.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasActive = context.active || selectedContext?.name == oldName
            contexts = contexts.map {
                guard $0.id == context.id else { return $0 }
                return KubeContext(name: name, cluster: $0.cluster, user: $0.user, namespace: $0.namespace, active: $0.active)
            }
            selectedContext = contexts.first(where: { $0.active }) ?? selectedContext
            if wasActive {
                CoreClient.setApplicationSelectedContext(name)
                if let status = try? decode((try await client.request("kubeconfig.status")).result, as: KubeconfigStatus.self) {
                    kubeconfigStatus = status
                }
            }
            var queriesMigrated = false
            savedResourceQueries = savedResourceQueries.map { query in
                guard query.contextName == oldName else { return query }
                queriesMigrated = true
                return SavedResourceQuery(
                    id: query.id,
                    name: query.name,
                    contextName: name,
                    resourceTypeID: query.resourceTypeID,
                    namespace: query.namespace,
                    labelSelector: query.labelSelector,
                    fieldSelector: query.fieldSelector,
                    createdAt: query.createdAt
                )
            }
            if queriesMigrated {
                persistSavedResourceQueries()
            }
            if let entries = navigationHistoryByContext.removeValue(forKey: oldName) {
                let migrated = entries.map { entry in
                    ResourceNavigationEntry(
                        resourceTypeID: entry.resourceTypeID,
                        kind: entry.kind,
                        resource: entry.resource,
                        namespace: entry.namespace,
                        labelSelector: entry.labelSelector,
                        fieldSelector: entry.fieldSelector,
                        contextName: name,
                        visitedAt: entry.visitedAt
                    )
                }
                navigationHistoryByContext[name] = migrated
                navigationCursorByContext[name] = navigationCursorByContext.removeValue(forKey: oldName) ?? migrated.indices.last
                let wasVisited = activeContextsVisitedInSession.remove(oldName) != nil
                activeContextsVisitedInSession.remove(name)
                if wasVisited {
                    activeContextsVisitedInSession.insert(name)
                }
                persistNavigationHistory()
            } else {
                navigationCursorByContext.removeValue(forKey: oldName)
                navigationHistoryByContext.removeValue(forKey: name)
                navigationCursorByContext.removeValue(forKey: name)
                activeContextsVisitedInSession.remove(name)
                if activeContextsVisitedInSession.remove(oldName) != nil {
                    activeContextsVisitedInSession.insert(name)
                }
                persistNavigationHistory()
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func copyKubeContext(_ context: KubeContext, to newName: String, namespace: String) async -> KubeContext? {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != context.name else { return nil }
        do {
            _ = try await client.request("context.copy", parameters: .object([
                "source": .string(context.name), "newName": .string(name), "namespace": .string(namespace.trimmingCharacters(in: .whitespacesAndNewlines)), "confirm": .bool(true),
            ]))
            let copy = KubeContext(name: name, cluster: context.cluster, user: context.user, namespace: namespace.trimmingCharacters(in: .whitespacesAndNewlines), active: false)
            contexts.append(copy)
            contexts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return copy
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func deleteKubeContext(_ context: KubeContext) async -> Bool {
        guard !context.active else {
            errorMessage = "Select a different context before deleting the active context."
            return false
        }
        do {
            _ = try await client.request("context.delete", parameters: .object([
                "name": .string(context.name), "confirm": .bool(true),
            ]))
            let deletedName = context.name.trimmingCharacters(in: .whitespacesAndNewlines)
            contexts.removeAll { $0.id == context.id }
            let removedHistory = navigationHistoryByContext.removeValue(forKey: deletedName) != nil
            navigationCursorByContext.removeValue(forKey: deletedName)
            activeContextsVisitedInSession.remove(deletedName)
            if removedHistory {
                persistNavigationHistory()
            }
            let previousQueryCount = savedResourceQueries.count
            savedResourceQueries.removeAll { $0.contextName == deletedName }
            if savedResourceQueries.count != previousQueryCount {
                persistSavedResourceQueries()
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func loadNamespaces(preferContextDefault: Bool = false) async {
        guard !isShutDown && !Task.isCancelled else { return }
        let ctxGeneration = contextGeneration
        let contextDefault = selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            let serverNamespaces = try decodeArray((try await client.request("namespace.list")).result, as: String.self)
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            namespaceDiagnostic = nil
            var merged = Set(serverNamespaces)
            merged.formUnion(customNamespaces)
            if !contextDefault.isEmpty { merged.insert(contextDefault) }
            namespaces = [NamespaceSelection.all] + merged.sorted()
            if !namespaces.contains(selectedNamespace) {
                selectedNamespace = (preferContextDefault && !contextDefault.isEmpty) ? contextDefault : NamespaceSelection.all
            }
        } catch {
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            namespaceDiagnostic = OperationalDiagnostic.forNamespaceList(
                error,
                fallbackNamespace: contextDefault.isEmpty ? nil : contextDefault
            )
            var fallback = Set(customNamespaces)
            fallback.formUnion(favoriteNamespaces)
            if !contextDefault.isEmpty {
                fallback.insert(contextDefault)
            } else if fallback.isEmpty {
                fallback.insert("default")
            }
            namespaces = [NamespaceSelection.all] + fallback.sorted()
            if !contextDefault.isEmpty && (selectedNamespace == NamespaceSelection.all || !namespaces.contains(selectedNamespace)) {
                selectedNamespace = contextDefault
            } else if !namespaces.contains(selectedNamespace) {
                selectedNamespace = fallback.sorted().first ?? NamespaceSelection.all
            }
        }
    }
}
