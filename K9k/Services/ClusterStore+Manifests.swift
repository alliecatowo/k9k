import Foundation

extension ClusterStore {
    func fetchManifest(type: ResourceType, resource: ResourceSummary) async throws -> ManifestDocument {
        try decode((try await client.request("manifest.get", parameters: operationParameters(type: type, resource: resource))).result, as: ManifestDocument.self)
    }

    func validateManifest(type: ResourceType, document: ManifestDocument, source: String) async throws -> ManifestApplyResult {
        try await submitManifest(type: type, document: document, source: source, confirm: false)
    }

    func diffManifest(type: ResourceType, document: ManifestDocument, source: String) async throws -> ManifestDiffResult {
        var parameters = type.requestParameters.objectValue ?? [:]
        let identity = document.identity
        parameters["namespace"] = .string(identity.namespace ?? "")
        parameters["name"] = .string(identity.name)
        parameters["expectedUID"] = .string(identity.uid)
        parameters["kind"] = .string(identity.kind)
        parameters["manifest"] = .string(source)
        return try decode((try await client.request("manifest.diff", parameters: .object(parameters))).result, as: ManifestDiffResult.self)
    }

    func diffImportedManifest(source: String) async throws -> ManifestDiffResult {
        try decode((try await client.request("manifest.diffImported", parameters: .object([
            "manifest": .string(source),
        ]))).result, as: ManifestDiffResult.self)
    }

    func applyManifest(type: ResourceType, document: ManifestDocument, source: String) async throws -> ManifestApplyResult {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before applying manifest changes.")
        }
        let ctxGeneration = contextGeneration
        let identity = document.identity
        let targetSummary: ResourceSummary
        if let selected = selectedSelectedResource, selected.uid == identity.uid {
            targetSummary = selected
        } else {
            let apiVersion = (identity.group?.isEmpty == false)
                ? "\(identity.group!)/\(identity.version)"
                : identity.version
            targetSummary = ResourceSummary(
                apiVersion: apiVersion,
                kind: identity.kind,
                namespace: identity.namespace,
                name: identity.name,
                uid: identity.uid,
                resourceVersion: "",
                createdAt: .distantPast,
                age: "",
                status: "",
                labels: nil,
                columns: nil,
                raw: nil
            )
        }
        let review = await updateManifestAccess(for: targetSummary, type: type)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else {
            throw CancellationError()
        }
        guard review?.allowed == true else {
            throw CoreError(
                code: "forbidden",
                message: review?.reason ?? "The active Kubernetes identity is not authorized to patch this manifest."
            )
        }
        return try await submitManifest(type: type, document: document, source: source, confirm: true)
    }

    func importMixedManifests(source: String, confirm: Bool) async throws -> ManifestBatchApplyResult {
        let parameters: JSONValue = .object([
            "manifest": .string(source),
            "confirm": .bool(confirm),
        ])
        return try decode((try await client.request("manifest.applyMixed", parameters: parameters)).result, as: ManifestBatchApplyResult.self)
    }

    func deleteImportedManifestBatch(_ items: [ManifestIdentity], confirm: Bool) async throws -> ManifestBatchDeleteResult {
        let identities: [JSONValue] = items.map { identity in
            .object([
                "group": .string(identity.group ?? ""),
                "version": .string(identity.version),
                "resource": .string(identity.resource),
                "namespaced": .bool(identity.namespaced),
                "namespace": .string(identity.namespace ?? ""),
                "name": .string(identity.name),
                "uid": .string(identity.uid),
                "kind": .string(identity.kind),
            ])
        }
        return try decode((try await client.request("manifest.deleteBatch", parameters: .object([
            "items": .array(identities), "confirm": .bool(confirm),
        ]))).result, as: ManifestBatchDeleteResult.self)
    }

    @discardableResult
    func openImportedManifest(_ document: ManifestDocument) async -> Bool {
        let identity = document.identity
        guard let contextName = selectedContext?.name else {
            errorMessage = "Connect to a Kubernetes context before following an imported object."
            return false
        }
        guard let type = discoveredResources.first(where: {
            $0.group == (identity.group ?? "") &&
                $0.version == identity.version &&
                $0.resource == identity.resource &&
                $0.namespaced == identity.namespaced &&
                $0.kind == identity.kind
        }) else {
            errorMessage = "K9k could not find the exact \(identity.group.map { "\($0)/" } ?? "")\(identity.version)/\(identity.resource) API resource in this context. Refresh discovery and try again."
            return false
        }

        let namespace: String
        if type.namespaced {
            guard let value = identity.namespace?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                errorMessage = "K9k cannot follow \(identity.kind)/\(identity.name) because the import result has no namespace."
                return false
            }
            namespace = value
        } else {
            guard identity.namespace?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
                errorMessage = "K9k cannot follow \(identity.kind)/\(identity.name) because a cluster-scoped import result contains a namespace."
                return false
            }
            namespace = NamespaceSelection.all
        }
        guard !identity.uid.isEmpty else {
            errorMessage = "K9k cannot follow \(identity.kind)/\(identity.name) because Kubernetes did not return an immutable UID."
            return false
        }

        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        selectedNamespace = namespace
        labelSelector = ""
        fieldSelector = "metadata.name=\(identity.name)"
        selectorResourceTypeID = type.id
        selectedResources.removeAll()
        selectedResourceType = type
        isRestoringNavigation = wasRestoring
        recordNavigation(to: type)

        await loadResources()
        guard selectedContext?.name == contextName,
              selectedResourceType?.id == type.id,
              selectedNamespace == namespace,
              fieldSelector == "metadata.name=\(identity.name)" else {
            return false
        }
        guard let target = resources.first(where: {
            $0.name == identity.name &&
                (!type.namespaced || $0.namespace == namespace) &&
                $0.uid == identity.uid
        }) else {
            errorMessage = "\(identity.kind)/\(identity.name) is no longer the object returned by the import. It may have been deleted or recreated."
            return false
        }
        selectedResources = [target.id]
        return true
    }

    func submitManifest(type: ResourceType, document: ManifestDocument, source: String, confirm: Bool) async throws -> ManifestApplyResult {
        var parameters = type.requestParameters.objectValue ?? [:]
        let identity = document.identity
        parameters["namespace"] = .string(identity.namespace ?? "")
        parameters["name"] = .string(identity.name)
        parameters["expectedUID"] = .string(identity.uid)
        parameters["kind"] = .string(identity.kind)
        parameters["manifest"] = .string(source)
        parameters["confirm"] = .bool(confirm)
        return try decode((try await client.request("manifest.apply", parameters: .object(parameters))).result, as: ManifestApplyResult.self)
    }
}
