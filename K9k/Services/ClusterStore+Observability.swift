import Foundation

private struct PulseMetricsCollectionResult {
    let resource: String
    let items: [ResourceMetrics]
    let state: MetricsCollectionState
    let message: String?
    let sampledAt: Date

    var diagnostic: MetricsCollectionDiagnostic {
        MetricsCollectionDiagnostic(
            resource: resource, state: state, itemCount: items.count,
            message: message, sampledAt: sampledAt
        )
    }
}

extension ClusterStore {
    var hasUsablePulseMetrics: Bool {
        pulseMetricsDiagnostics.contains { $0.state == .available }
    }

    func openPulseDrilldown(for resource: ResourceSummary) {
        guard resource.kind == "Pod" || resource.kind == "Node" else { return }
        pulseDrilldownTarget = PulseDrilldownTarget(kind: resource.kind, namespace: resource.namespace, name: resource.name)
    }

    func clearPulseDrilldown() {
        pulseDrilldownTarget = nil
    }

    func loadRelationships(for resource: ResourceSummary?, type: ResourceType?) async {
        guard !isShutDown && !Task.isCancelled else { return }
        guard let resource, let type else { relationshipGraph = nil; return }
        relationshipLoadGeneration += 1
        let generation = relationshipLoadGeneration
        let ctxGeneration = contextGeneration
        isLoadingRelationships = true
        defer {
            if generation == relationshipLoadGeneration {
                isLoadingRelationships = false
            }
        }
        do {
            let graph = try decode(
                (try await client.request("relationships.get", parameters: operationParameters(type: type, resource: resource))).result,
                as: RelationshipGraph.self
            )
            guard !isShutDown && !Task.isCancelled, generation == relationshipLoadGeneration, ctxGeneration == contextGeneration else { return }
            relationshipGraph = graph
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == relationshipLoadGeneration, ctxGeneration == contextGeneration else { return }
            relationshipGraph = nil
            errorMessage = error.localizedDescription
        }
    }

    func fetchRelationships(for resource: ResourceSummary, type: ResourceType) async throws -> RelationshipGraph {
        let envelope = try await client.request("relationships.get", parameters: operationParameters(type: type, resource: resource))
        return try decode(envelope.result, as: RelationshipGraph.self)
    }

    @discardableResult
    func openRelationshipNode(_ node: RelationshipNode) async -> Bool {
        guard node.resolved else {
            errorMessage = "\(node.kind)/\(node.name) could not be resolved from this relationship snapshot."
            return false
        }
        guard let type = resourceType(apiVersion: node.apiVersion, kind: node.kind) else {
            errorMessage = "\(node.apiVersion) \(node.kind) is not available in this cluster's API discovery."
            return false
        }
        guard !type.namespaced || !(node.namespace ?? "").isEmpty else {
            errorMessage = "K9k cannot open \(node.kind)/\(node.name) because its namespace is unknown."
            return false
        }

        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        selectedNamespace = type.namespaced ? (node.namespace ?? NamespaceSelection.all) : NamespaceSelection.all
        labelSelector = ""
        fieldSelector = "metadata.name=\(node.name)"
        selectorResourceTypeID = type.id
        selectedResources.removeAll()
        selectedResourceType = type
        isRestoringNavigation = wasRestoring
        recordNavigation(to: type)

        await loadResources()
        guard selectedResourceType?.id == type.id else { return false }
        guard let target = resources.first(where: {
            $0.name == node.name && (!type.namespaced || $0.namespace == node.namespace)
        }) else {
            errorMessage = "\(node.kind)/\(node.name) is no longer available in \(type.namespaced ? (node.namespace ?? "this namespace") : "this cluster")."
            return false
        }
        selectedResources = [target.id]
        return true
    }

    @discardableResult
    func loadEvents(for resource: ResourceSummary?, preserveDiagnosticOnRetry: Bool = false) async -> Bool {
        guard !isShutDown && !Task.isCancelled else { return false }
        eventsGeneration &+= 1
        let generation = eventsGeneration
        let ctxGeneration = contextGeneration
        if !preserveDiagnosticOnRetry {
            eventsDiagnostic = nil
        }
        guard let resource else {
            events = []
            eventsDiagnostic = nil
            return false
        }
        let namespace = resource.namespace ?? ""
        guard !namespace.isEmpty || !resource.uid.isEmpty else {
            events = []
            eventsDiagnostic = nil
            return false
        }
        do {
            let loaded = try decodeArray((try await client.request("resource.events", parameters: .object(["namespace": .string(namespace), "uid": .string(resource.uid)]))).result, as: ClusterEvent.self)
            guard !isShutDown && !Task.isCancelled, generation == eventsGeneration, ctxGeneration == contextGeneration else { return false }
            events = loaded
            eventsDiagnostic = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == eventsGeneration, ctxGeneration == contextGeneration else { return false }
            events = []
            let diagnostic = OperationalDiagnostic.forEvents(error, resource: resource)
            eventsDiagnostic = diagnostic
            return diagnostic.category != .forbidden && diagnostic.category != .unauthorized
        }
    }

    func loadMetrics(for resource: ResourceSummary?) async {
        guard !isShutDown && !Task.isCancelled else { return }
        resourceMetricsGeneration &+= 1
        let generation = resourceMetricsGeneration
        let ctxGeneration = contextGeneration
        resourceMetrics = nil
        metricsDiagnostic = nil
        guard let resource else { return }
        let metricResource: String
        switch resource.kind {
        case "Pod": metricResource = "pods"
        case "Node": metricResource = "nodes"
        default: return
        }
        isLoadingMetrics = true
        defer {
            if generation == resourceMetricsGeneration { isLoadingMetrics = false }
        }
        var parameters: [String: JSONValue] = [
            "resource": .string(metricResource),
            "name": .string(resource.name)
        ]
        if metricResource == "pods", let namespace = resource.namespace {
            parameters["namespace"] = .string(namespace)
        }
        do {
            let response = try decode((try await client.request("metrics.list", parameters: .object(parameters))).result, as: MetricsListResponse.self)
            guard !isShutDown && !Task.isCancelled, generation == resourceMetricsGeneration, ctxGeneration == contextGeneration else { return }
            resourceMetrics = response.items.first
            metricsDiagnostic = nil
        } catch is CancellationError {
            return
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == resourceMetricsGeneration, ctxGeneration == contextGeneration else { return }
            let diagnostic = OperationalDiagnostic.forMetrics(error, resource: resource)
            metricsDiagnostic = diagnostic
        }
    }

    @discardableResult
    func loadPulseMetrics() async -> Bool {
        guard !isShutDown && !Task.isCancelled else { return false }
        guard !isLoadingPulseMetrics else { return false }
        let ctxGeneration = contextGeneration
        isLoadingPulseMetrics = true
        defer { isLoadingPulseMetrics = false }
        pulseMetricsUnavailableMessage = nil
        async let nodeResult = fetchPulseMetrics(resource: "nodes")
        async let podResult = fetchPulseMetrics(resource: "pods")
        let (nodes, pods) = await (nodeResult, podResult)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return false }

        pulseNodeMetrics = nodes.items
        pulsePodMetrics = pods.items
        pulseMetricsDiagnostics = [nodes.diagnostic, pods.diagnostic]

        if !hasUsablePulseMetrics {
            pulseMetricsUnavailableMessage = pulseMetricsDiagnostics
                .map { diagnostic in
                    "\(diagnostic.title): \(diagnostic.message ?? diagnostic.state.displayName)"
                }
                .joined(separator: "\n")
        }
        return true
    }

    private func fetchPulseMetrics(resource: String) async -> PulseMetricsCollectionResult {
        let sampledAt = Date.now
        do {
            let envelope = try await client.request("metrics.list", parameters: .object(["resource": .string(resource)]))
            let response = try decode(envelope.result, as: MetricsListResponse.self)
            return PulseMetricsCollectionResult(resource: resource, items: response.items, state: .available, message: nil, sampledAt: sampledAt)
        } catch let error as CoreError {
            let state: MetricsCollectionState = error.code == "metrics_unavailable" ? .unavailable : .failed
            return PulseMetricsCollectionResult(resource: resource, items: [], state: state, message: error.message, sampledAt: sampledAt)
        } catch is CancellationError {
            return PulseMetricsCollectionResult(resource: resource, items: [], state: .failed, message: "Sampling cancelled.", sampledAt: sampledAt)
        } catch {
            return PulseMetricsCollectionResult(resource: resource, items: [], state: .failed, message: "K9k could not load metrics: \(error.localizedDescription)", sampledAt: sampledAt)
        }
    }
}
