import AppKit
import Foundation

extension ClusterStore {
    func loadResources(resetWatchAttempts: Bool = true) async {
        guard !isShutDown && !Task.isCancelled else { return }
        guard let type = selectedResourceType else { return }
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        resourceLoadGeneration &+= 1
        let generation = resourceLoadGeneration
        let ctxGeneration = contextGeneration
        resourceListDiagnostic = nil
        watchDiagnostic = nil
        if selectorResourceTypeID != type.id {
            labelSelector = ""
            fieldSelector = ""
        }
        let previousStreamID = activeStreamID
        activeStreamID = nil
        watchStartedAt = nil
        if let previousStreamID { await client.cancel(streamID: previousStreamID) }
        guard !isShutDown && !Task.isCancelled,
              generation == resourceLoadGeneration,
              ctxGeneration == contextGeneration,
              selectedResourceType?.id == type.id else { return }
        isLoading = true
        defer {
            if generation == resourceLoadGeneration { isLoading = false }
        }
        do {
            let streamID = UUID().uuidString
            let namespace = selectedNamespace == NamespaceSelection.all ? "" : selectedNamespace
            var params = type.requestParameters.objectValue ?? [:]
            params["namespace"] = .string(namespace)
            params["selector"] = .string(labelSelector)
            params["fieldSelector"] = .string(fieldSelector)
            params["limit"] = .number(Double(resourcePageLimit))
            params["columns"] = .array(browserProjectionPaths(for: type).map(JSONValue.string))
            var continuation: String?
            var snapshotResourceVersion = ""
            beginResourceSnapshot()
            repeat {
                if let continuation, !continuation.isEmpty { params["continue"] = .string(continuation) }
                else { params.removeValue(forKey: "continue") }
                let page = try decode((try await client.request("resource.listPage", parameters: .object(params))).result, as: ResourceListPage.self)
                guard !isShutDown && !Task.isCancelled,
                      generation == resourceLoadGeneration,
                      ctxGeneration == contextGeneration,
                      selectedResourceType?.id == type.id else { return }
                if snapshotResourceVersion.isEmpty { snapshotResourceVersion = page.resourceVersion }
                appendResourcePage(page.items)
                loadedResourceCount = resources.count
                remainingResourceCount = page.remainingItemCount
                continuation = page.continue
            } while continuation?.isEmpty == false
            guard !isShutDown && !Task.isCancelled,
                  generation == resourceLoadGeneration,
                  ctxGeneration == contextGeneration,
                  selectedResourceType?.id == type.id else { return }
            if !activeSortOrder.isEmpty {
                sortResources(using: activeSortOrder)
            } else {
                applyK9sViewSort(for: type)
            }
            if resetWatchAttempts {
                watchReconnectAttempts = 0
            }
            activeStreamID = streamID
            params.removeValue(forKey: "continue")
            params["streamID"] = .string(streamID)
            params["resourceVersion"] = .string(snapshotResourceVersion)
            params["compact"] = .bool(true)

            let client = self.client
            let watchParams = JSONValue.object(params)
            let result = await Task { @MainActor in
                try await client.request("resource.watch", parameters: watchParams)
            }.result
            let owned = !isShutDown
                && !Task.isCancelled
                && generation == resourceLoadGeneration
                && ctxGeneration == contextGeneration
                && activeStreamID == streamID
            switch result {
            case .success:
                if !owned {
                    if activeStreamID == streamID {
                        activeStreamID = nil
                        watchStartedAt = nil
                    }
                    if !isShutDown {
                        await Task { @MainActor in await client.cancel(streamID: streamID) }.value
                    }
                }
            case .failure(let error):
                if activeStreamID == streamID {
                    activeStreamID = nil
                    watchStartedAt = nil
                }
                if !isShutDown && !Task.isCancelled && generation == resourceLoadGeneration && ctxGeneration == contextGeneration && !(error is CancellationError) {
                    watchDiagnostic = OperationalDiagnostic.forWatch(error, type: type, namespace: selectedNamespace)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !isShutDown && !Task.isCancelled,
                  generation == resourceLoadGeneration,
                  ctxGeneration == contextGeneration else { return }
            resourceListDiagnostic = OperationalDiagnostic.forResourceList(
                error,
                type: type,
                namespace: selectedNamespace,
                suggestedNamespace: suggestedRecoveryNamespace
            )
        }
    }

    /// Resolves the active K9s `views.yaml` definition once for both the
    /// browser layout and the lean backend projection.
    func customColumns(for type: ResourceType) -> [K9sViewColumn] {
        guard let view = k9sConfig?.view(for: type, namespace: selectedNamespace) else { return [] }
        return view.columns.compactMap { K9sViewColumn.parse($0, for: type) }
    }

    func browserColumns(for type: ResourceType) -> [K9sViewColumn] {
        let configured = customColumns(for: type)
        return configured.isEmpty ? K9sViewColumn.nativeColumns(for: type) : configured
    }

    /// Capped at 32 paths to stay within the helper's `resource.listPage` limit.
    func browserProjectionPaths(for type: ResourceType) -> [String] {
        Array(Array(Set(browserColumns(for: type).flatMap(\.projectionPaths))).sorted().prefix(32))
    }

    @discardableResult
    func applyK9sViewSort(for type: ResourceType) -> Bool {
        guard let view = k9sConfig?.view(for: type, namespace: selectedNamespace) else { return false }
        let pieces = view.sortColumn.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard pieces.count == 2,
              let column = customColumns(for: type).first(where: { $0.matchesSortHeader(pieces[0]) })
        else { return false }
        let ascending = pieces[1].lowercased() == "asc"
        resources.sort {
            let result = column.compare($0, $1)
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
        resourceIndexByID = Dictionary(
            resources.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { _, latest in latest }
        )
        recomputeVisibleResources()
        return true
    }

    func beginResourceSnapshot() {
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        resources.removeAll(keepingCapacity: true)
        visibleResources.removeAll(keepingCapacity: true)
        resourceIndexByID.removeAll(keepingCapacity: true)
        loadedResourceCount = 0
        remainingResourceCount = nil
    }

    /// Appends a bounded server page, deduplicating IDs in place so rows
    /// repeated across continuation pages never corrupt `resourceIndexByID`.
    func appendResourcePage(_ page: [ResourceSummary]) {
        guard !page.isEmpty else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !query.isEmpty

        for resource in page {
            if let existingIndex = resourceIndexByID[resource.id], resources.indices.contains(existingIndex) {
                resources[existingIndex] = resource
                let matches = !hasQuery || matchesSearchQuery(resource, query: query)
                if let visibleIndex = visibleResources.firstIndex(where: { $0.id == resource.id }) {
                    if matches {
                        visibleResources[visibleIndex] = resource
                    } else {
                        visibleResources.remove(at: visibleIndex)
                    }
                } else if matches {
                    visibleResources.append(resource)
                }
            } else {
                resourceIndexByID[resource.id] = resources.count
                resources.append(resource)
                if !hasQuery || matchesSearchQuery(resource, query: query) {
                    visibleResources.append(resource)
                }
            }
        }
        loadedResourceCount = resources.count
    }

    func sortResources(using order: [K9sColumnSortComparator]) {
        activeSortOrder = order
        resources.sort(using: order)
        resourceIndexByID = Dictionary(
            resources.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { _, latest in latest }
        )
        recomputeVisibleResources()
    }

    func sortResources(using order: [KeyPathComparator<ResourceSummary>]) {
        resources.sort(using: order)
        resourceIndexByID = Dictionary(
            resources.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { _, latest in latest }
        )
        recomputeVisibleResources()
    }

    func selectResourceType(_ type: ResourceType) {
        guard selectedResourceType != type else { return }
        if selectorResourceTypeID != type.id {
            labelSelector = ""
            fieldSelector = ""
            selectorResourceTypeID = nil
        }
        activeSortOrder = []
        selectedResourceType = type
        selectedResources.removeAll()
        deleteAccess = nil
        scaleAccess = nil
        restartAccess = nil
        rollbackAccess = nil
        execAccess = nil
        manifestAccess = nil
        relationshipGraph = nil
    }

    func clearSelectedResourceType() {
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        resourceLoadGeneration &+= 1
        let previousStreamID = activeStreamID
        activeStreamID = nil
        watchStartedAt = nil
        selectedResourceType = nil
        selectedResources.removeAll()
        beginResourceSnapshot()
        if let previousStreamID, !isShutDown {
            Task { @MainActor in await client.cancel(streamID: previousStreamID) }
        }
    }

    func openHelmReleases() async {
        guard let secrets = preferredResource(named: "secrets") else { return }
        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        labelSelector = "owner=helm"
        fieldSelector = ""
        selectorResourceTypeID = secrets.id
        if selectedResourceType == secrets { recordNavigation(to: secrets) }
        else { selectResourceType(secrets) }
        await loadResources()
    }

    func loadSelectedResourceSummary(for selection: ResourceSummary.ID?) async {
        events = []
        eventsDiagnostic = nil
        selectedResourceHydrationDiagnostic = nil
        resourceMetrics = nil
        metricsDiagnostic = nil
        isLoadingMetrics = false
        if rolloutHistoryResourceID != selection {
            rolloutHistoryGeneration &+= 1
            isLoadingRolloutHistory = false
            rolloutHistory = nil
            rolloutHistoryResourceID = nil
            rolloutDiagnostic = nil
            rolloutRollbackDiagnostic = nil
        }
        scaleAccess = nil
        restartAccess = nil
        rollbackAccess = nil
        cronJobTriggerAccess = nil
        nodePatchAccess = nil
        nodeDrainAccess = nil
        execAccess = nil
        attachAccess = nil
        debugAccess = nil
        manifestAccess = nil

        guard let initialResource = resource(for: selection) else {
            hydrationGeneration &+= 1
            eventsGeneration &+= 1
            resourceMetricsGeneration &+= 1
            isHydratingSelectedResource = false
            deleteAccess = nil
            isCheckingDeleteAccess = false
            return
        }

        let resource = await hydrateResourceIfNeeded(initialResource)
        guard selectedResources.contains(resource.id) else { return }

        async let deleteReview: Void = updateDeleteAccess()
        async let metrics: Void = loadMetrics(for: resource)
        _ = await (deleteReview, metrics)
    }

    func retrySelectedResourceHydration() async {
        guard let selected = resource(for: selectedResources.first) else { return }
        _ = await hydrateResourceIfNeeded(selected, force: true)
    }

    func hydrateResourceIfNeeded(_ resource: ResourceSummary, force: Bool = false) async -> ResourceSummary {
        guard !isShutDown && !Task.isCancelled else { return resource }
        guard (force || resource.raw == nil), let type = selectedResourceType else { return resource }
        hydrationGeneration &+= 1
        let generation = hydrationGeneration
        let ctxGeneration = contextGeneration
        selectedResourceHydrationDiagnostic = nil
        isHydratingSelectedResource = true
        defer {
            if generation == hydrationGeneration { isHydratingSelectedResource = false }
        }
        do {
            let raw = try decode((try await client.request("resource.get", parameters: operationParameters(type: type, resource: resource))).result, as: JSONValue.self)
            guard !isShutDown && !Task.isCancelled,
                  generation == hydrationGeneration,
                  ctxGeneration == contextGeneration,
                  let index = resourceIndexByID[resource.id],
                  resources.indices.contains(index),
                  resources[index].id == resource.id else { return resource }
            let latest = resources[index]
            let hydrated = ResourceSummary(
                apiVersion: latest.apiVersion, kind: latest.kind, namespace: latest.namespace, name: latest.name, uid: latest.uid,
                resourceVersion: latest.resourceVersion, createdAt: latest.createdAt, age: latest.age, status: latest.status,
                labels: latest.labels, columns: latest.columns, raw: raw
            )
            resources[index] = hydrated
            // Update only the matching visible row instead of re-filtering the table.
            if visibleResources.indices.contains(index), visibleResources[index].id == hydrated.id {
                visibleResources[index] = hydrated
            } else if let visibleIndex = visibleResources.firstIndex(where: { $0.id == hydrated.id }) {
                visibleResources[visibleIndex] = hydrated
            }
            selectedResourceHydrationDiagnostic = nil
            return hydrated
        } catch is CancellationError {
            return resource
        } catch {
            guard !isShutDown && !Task.isCancelled else { return resource }
            if generation == hydrationGeneration,
               ctxGeneration == contextGeneration,
               selectedResources.contains(resource.id) {
                selectedResourceHydrationDiagnostic = OperationalDiagnostic.forResourceGet(error, type: type, resource: resource)
            }
            return resource
        }
    }

    func copySelectedName() {
        copyNames(for: selectedResources)
    }

    func copyNames(for ids: Set<ResourceSummary.ID>) {
        guard !ids.isEmpty else { return }
        let names = resources.filter { ids.contains($0.id) }.map(\.name)
        guard !names.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names.joined(separator: "\n"), forType: .string)
    }

    func ensureDefaultResourceSelection() {
        if let current = selectedResourceType, discoveredResources.contains(current) {
            seedNavigationIfEmpty(for: current)
            return
        }
        let defaultType = preferredResource(named: "pods") ?? discoveredResources.first
        if defaultType == nil || selectorResourceTypeID != defaultType?.id {
            labelSelector = ""
            fieldSelector = ""
            selectorResourceTypeID = nil
            selectedResources.removeAll()
        }
        selectedResourceType = defaultType
    }

    private static let preferredAPIGroupsByResource: [String: String] = [
        "pods": "",
        "nodes": "",
        "namespaces": "",
        "events": "",
        "services": "",
        "endpoints": "",
        "configmaps": "",
        "secrets": "",
        "serviceaccounts": "",
        "persistentvolumeclaims": "",
        "persistentvolumes": "",
        "replicationcontrollers": "",
        "deployments": "apps",
        "statefulsets": "apps",
        "daemonsets": "apps",
        "replicasets": "apps",
        "jobs": "batch",
        "cronjobs": "batch",
        "ingresses": "networking.k8s.io",
        "networkpolicies": "networking.k8s.io",
        "endpointslices": "discovery.k8s.io",
        "storageclasses": "storage.k8s.io",
        "roles": "rbac.authorization.k8s.io",
        "rolebindings": "rbac.authorization.k8s.io",
        "clusterroles": "rbac.authorization.k8s.io",
        "clusterrolebindings": "rbac.authorization.k8s.io",
    ]

    func rebuildPreferredResourceCache() {
        var cache: [String: ResourceType] = [:]
        for (resourceName, preferredGroup) in Self.preferredAPIGroupsByResource {
            if let exact = discoveredResources.first(where: { $0.resource == resourceName && $0.group == preferredGroup }) {
                cache[resourceName] = exact
            } else if preferredGroup.isEmpty, let fallback = discoveredResources.first(where: { $0.resource == resourceName }) {
                cache[resourceName] = fallback
            } else if let fallback = discoveredResources.first(where: { $0.resource == resourceName && $0.group == preferredGroup }) ?? discoveredResources.first(where: { $0.resource == resourceName }) {
                cache[resourceName] = fallback
            }
        }
        preferredResourceByName = cache
    }

    func preferredResource(named name: String) -> ResourceType? {
        if let cached = preferredResourceByName[name] { return cached }
        if let expectedGroup = Self.preferredAPIGroupsByResource[name] {
            return discoveredResources.first { $0.resource == name && $0.group == expectedGroup }
                ?? discoveredResources.first { $0.resource == name }
        }
        return discoveredResources.first { $0.resource == name && $0.group.isEmpty }
            ?? discoveredResources.first { $0.resource == name }
    }

    func resourceType(forGVR value: String) -> ResourceType? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return discoveredResources.first { $0.gvr.lowercased() == normalized || $0.resource.lowercased() == normalized }
    }

    func resourceType(apiVersion: String, kind: String) -> ResourceType? {
        let components = apiVersion.split(separator: "/", omittingEmptySubsequences: true)
        guard let version = components.last else { return nil }
        let group = components.dropLast().joined(separator: "/")
        return discoveredResources.first {
            $0.group.caseInsensitiveCompare(group) == .orderedSame &&
                $0.version.caseInsensitiveCompare(String(version)) == .orderedSame &&
                $0.kind.caseInsensitiveCompare(kind) == .orderedSame
        }
    }

    func scheduleWatchVisibleRefresh(for type: ResourceType?) {
        let hasCustomView = type.flatMap { k9sConfig?.view(for: $0, namespace: selectedNamespace) } != nil
        if resources.count <= 200 && !hasCustomView {
            recomputeVisibleResources()
            return
        }
        watchCoalesceTask?.cancel()
        let expectedContextGeneration = contextGeneration
        let expectedResourceLoadGeneration = resourceLoadGeneration
        watchCoalesceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  !self.isShutDown,
                  self.contextGeneration == expectedContextGeneration,
                  self.resourceLoadGeneration == expectedResourceLoadGeneration else { return }
            self.watchCoalesceTask = nil
            if !self.activeSortOrder.isEmpty {
                self.sortResources(using: self.activeSortOrder)
            } else if let type = self.selectedResourceType {
                if !self.applyK9sViewSort(for: type) { self.recomputeVisibleResources() }
            } else {
                self.recomputeVisibleResources()
            }
        }
    }

    func handleWatchEvent(_ event: CoreEnvelope) {
        guard event.streamID == activeStreamID else { return }

        if event.type == "resource.watch.started" {
            watchStartedAt = Date()
            watchDiagnostic = nil
            return
        }
        if event.type == "resource.watch.closed" {
            let startedAt = watchStartedAt
            activeStreamID = nil
            watchStartedAt = nil
            watchCoalesceTask?.cancel()
            watchCoalesceTask = nil
            let reason = event.result?.objectValue?["reason"]?.stringValue ?? "completed"
            if reason == "cancelled" {
                return
            }
            if reason == "completed",
               let startedAt,
               Date().timeIntervalSince(startedAt) >= watchStabilityThreshold {
                watchReconnectAttempts = 0
            }
            guard watchReconnectAttempts < 3 else {
                if let type = selectedResourceType {
                    watchDiagnostic = OperationalDiagnostic.forWatch(
                        CoreError(code: "watch_closed", message: "K9k stopped reconnecting the resource watch after repeated failures. Use Retry or Refresh to reconnect."),
                        type: type,
                        namespace: selectedNamespace
                    )
                }
                return
            }
            watchReconnectAttempts += 1
            let expectedContextGeneration = contextGeneration
            let expectedResourceLoadGeneration = resourceLoadGeneration
            let delay = UInt64(watchReconnectAttempts * watchReconnectAttempts) * 500_000_000
            watchReconnectTask?.cancel()
            watchReconnectTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      !self.isShutDown,
                      self.activeStreamID == nil,
                      self.contextGeneration == expectedContextGeneration,
                      self.resourceLoadGeneration == expectedResourceLoadGeneration,
                      self.connectionState == .ready else { return }
                self.watchReconnectTask = nil
                await self.loadResources(resetWatchAttempts: false)
            }
            return
        }

        if event.type == "resource.watch.error" {
            let message = event.result?.objectValue?["message"]?.stringValue ?? "The resource watch reported an error."
            if let type = selectedResourceType {
                watchDiagnostic = OperationalDiagnostic.forWatch(
                    CoreError(code: "watch_error", message: message),
                    type: type,
                    namespace: selectedNamespace
                )
            }
            return
        }

        guard let result = event.result else { return }
        if event.type == "resource.watch.bookmark" {
            watchReconnectAttempts = 0
            return
        }
        if event.type == "resource.watch.event" {
            if result.objectValue?["type"]?.stringValue == "ERROR" {
                let message = result.objectValue?["resource"]?.objectValue?["message"]?.stringValue
                    ?? result.objectValue?["message"]?.stringValue
                    ?? "The resource watch reported an error event."
                if let type = selectedResourceType {
                    watchDiagnostic = OperationalDiagnostic.forWatch(
                        CoreError(code: "watch_error", message: message),
                        type: type,
                        namespace: selectedNamespace
                    )
                }
            } else {
                watchReconnectAttempts = 0
            }
            return
        }
        if event.type == "resource.deleted", let summary = try? decode(result, as: ResourceSummary.self) {
            watchReconnectAttempts = 0
            if let index = resourceIndexByID[summary.id], resources.indices.contains(index) {
                resources.remove(at: index)
                resourceIndexByID.removeValue(forKey: summary.id)
                for offset in index..<resources.count { resourceIndexByID[resources[offset].id] = offset }
                loadedResourceCount = resources.count
                scheduleWatchVisibleRefresh(for: selectedResourceType)
            }
        } else if ["resource.added", "resource.modified"].contains(event.type), let summary = try? decode(result, as: ResourceSummary.self) {
            watchReconnectAttempts = 0
            var previousVersion: String?
            var merged = summary
            if let index = resourceIndexByID[summary.id], resources.indices.contains(index) {
                let existing = resources[index]
                previousVersion = existing.resourceVersion
                if summary.raw == nil, let existingRaw = existing.raw {
                    merged = ResourceSummary(
                        apiVersion: summary.apiVersion, kind: summary.kind, namespace: summary.namespace, name: summary.name, uid: summary.uid,
                        resourceVersion: summary.resourceVersion, createdAt: summary.createdAt, age: summary.age, status: summary.status,
                        labels: summary.labels, columns: summary.columns, raw: existingRaw
                    )
                }
                resources[index] = merged
            } else {
                resourceIndexByID[summary.id] = resources.count
                resources.append(merged)
                loadedResourceCount = resources.count
            }
            scheduleWatchVisibleRefresh(for: selectedResourceType)
            if selectedResources.contains(summary.id),
               summary.resourceVersion != previousVersion,
               selectedResourceHydrationDiagnostic?.category != .forbidden {
                watchHydrationTask?.cancel()
                watchHydrationTask = Task { [weak self, merged] in
                    guard !Task.isCancelled, let self, !self.isShutDown else { return }
                    _ = await self.hydrateResourceIfNeeded(merged, force: true)
                }
            }
        }
    }
}
