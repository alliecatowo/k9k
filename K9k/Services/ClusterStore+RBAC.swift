import Foundation

extension ClusterStore {
    var canDeleteSelected: Bool {
        !isReadOnly && !selectedResources.isEmpty && deleteAccess?.allowed == true
    }

    var canScaleSelected: Bool {
        !isReadOnly && selectedResources.count == 1 && selectedScalableResource != nil && scaleAccess?.allowed == true
    }

    var isSelectedResourceScalable: Bool { selectedScalableResource != nil }

    var canRestartSelected: Bool {
        !isReadOnly && selectedRestartableResource != nil && restartAccess?.allowed == true
    }

    var isSelectedResourceRestartable: Bool { selectedRestartableResource != nil }

    var canRollbackSelected: Bool {
        !isReadOnly && selectedRollbackSource != nil && rollbackAccess?.allowed == true
    }

    var selectedRollbackDescription: String? {
        guard let source = selectedRollbackSource else { return nil }
        return "Deployment \(source.deployment) will receive the Pod template from inactive ReplicaSet \(source.replicaSet.name)\(source.revision.map { " (revision \($0))" } ?? "")."
    }

    var selectedCronJobResource: ResourceSummary? {
        guard selectedResourceType?.gvr == "batch/v1/cronjobs",
              selectedResources.count == 1,
              let resource = selectedSelectedResource,
              resource.namespace != nil else { return nil }
        return resource
    }

    var canTriggerSelectedCronJob: Bool {
        !isReadOnly && selectedCronJobResource != nil && cronJobTriggerAccess?.allowed == true
    }

    var selectedNodeResource: ResourceSummary? {
        guard selectedResources.count == 1, let resource = selectedSelectedResource, resource.kind == "Node" else { return nil }
        return resource
    }

    var canPatchSelectedNode: Bool { !isReadOnly && selectedNodeResource != nil && nodePatchAccess?.allowed == true }
    var canDrainSelectedNode: Bool { !isReadOnly && selectedNodeResource != nil && nodeDrainAccess?.allowed == true }

    var canOpenExec: Bool {
        !isReadOnly && selectedPodResource != nil && execAccess?.allowed == true
    }

    var canOpenAttach: Bool {
        !isReadOnly && selectedPodResource != nil && attachAccess?.allowed == true
    }

    var canDebugSelectedPod: Bool { !isReadOnly && selectedPodResource != nil && debugAccess?.allowed == true }

    var isSelectedResourcePod: Bool { selectedPodResource != nil }

    var canEditSelectedManifest: Bool {
        !isReadOnly && selectedResourceType != nil && selectedResources.count == 1 && manifestAccess?.allowed == true
    }

    var hasSelectedManifest: Bool { selectedResourceType != nil && selectedResources.count == 1 && selectedSelectedResource != nil }

    var selectedReplicaCount: Int {
        selectedScalableResource?.raw?.objectValue?["spec"]?.objectValue?["replicas"]?.intValue ?? 1
    }

    var selectedScalableResource: ResourceSummary? {
        guard let type = selectedResourceType,
              ["deployments", "statefulsets", "replicasets", "replicationcontrollers"].contains(type.resource),
              selectedResources.count == 1,
              let id = selectedResources.first else { return nil }
        return resource(for: id)
    }

    var selectedRestartableResource: ResourceSummary? {
        guard let type = selectedResourceType,
              ["deployments", "statefulsets", "daemonsets"].contains(type.resource),
              selectedResources.count == 1,
              let id = selectedResources.first else { return nil }
        return resource(for: id)
    }

    var selectedPodResource: ResourceSummary? {
        guard selectedResourceType?.resource == "pods",
              selectedResources.count == 1,
              let id = selectedResources.first,
              let resource = resource(for: id),
              resource.kind == "Pod" else { return nil }
        return resource
    }

    var singleSelectedResource: ResourceSummary? { selectedSelectedResource }

    var selectedSelectedResource: ResourceSummary? {
        guard selectedResources.count == 1, let id = selectedResources.first else { return nil }
        return resource(for: id)
    }

    func canDelete(ids: Set<ResourceSummary.ID>) -> Bool {
        !isReadOnly && !ids.isEmpty
    }

    @discardableResult
    func performAccessCheck(
        parameters: JSONValue,
        failurePrefix: String,
        generation: ReferenceWritableKeyPath<ClusterStore, Int>,
        result: ReferenceWritableKeyPath<ClusterStore, AccessReview?>,
        checking: ReferenceWritableKeyPath<ClusterStore, Bool>? = nil
    ) async -> AccessReview? {
        self[keyPath: generation] &+= 1
        let expectedGeneration = self[keyPath: generation]
        let expectedContextGeneration = contextGeneration
        if let checking { self[keyPath: checking] = true }
        defer {
            if let checking, self[keyPath: generation] == expectedGeneration {
                self[keyPath: checking] = false
            }
        }
        do {
            let review = try decode(
                (try await client.request("rbac.check", parameters: parameters)).result,
                as: AccessReview.self
            )
            guard !isShutDown && !Task.isCancelled,
                  self[keyPath: generation] == expectedGeneration,
                  contextGeneration == expectedContextGeneration else { return nil }
            self[keyPath: result] = review
            return review
        } catch {
            guard !isShutDown && !Task.isCancelled,
                  self[keyPath: generation] == expectedGeneration,
                  contextGeneration == expectedContextGeneration else { return nil }
            let denied = AccessReview(
                allowed: false,
                denied: false,
                reason: "\(failurePrefix): \(error.localizedDescription)",
                evaluationError: nil
            )
            self[keyPath: result] = denied
            return denied
        }
    }

    func updateDeleteAccess() async {
        deleteAccessGeneration &+= 1
        let generation = deleteAccessGeneration
        let ctxGeneration = contextGeneration
        guard let type = selectedResourceType else {
            deleteAccess = nil
            isCheckingDeleteAccess = false
            return
        }
        let selected = resources.filter { selectedResources.contains($0.id) }
        guard !selected.isEmpty else {
            deleteAccess = nil
            isCheckingDeleteAccess = false
            return
        }

        isCheckingDeleteAccess = true
        defer {
            if generation == deleteAccessGeneration { isCheckingDeleteAccess = false }
        }
        do {
            var finalReview: AccessReview?
            for resource in selected {
                let review = try decode(
                    (try await client.request("rbac.check", parameters: operationParameters(type: type, resource: resource, additional: ["verb": .string("delete")]))).result,
                    as: AccessReview.self
                )
                guard !isShutDown && !Task.isCancelled,
                      generation == deleteAccessGeneration,
                      ctxGeneration == contextGeneration else { return }
                finalReview = review
                if !review.allowed {
                    deleteAccess = review
                    return
                }
            }
            if !isShutDown && !Task.isCancelled,
               generation == deleteAccessGeneration,
               ctxGeneration == contextGeneration {
                deleteAccess = finalReview
            }
        } catch {
            if !isShutDown && !Task.isCancelled,
               generation == deleteAccessGeneration,
               ctxGeneration == contextGeneration {
                deleteAccess = AccessReview(allowed: false, denied: false, reason: "K9k could not verify delete permission: \(error.localizedDescription)", evaluationError: nil)
            }
        }
    }

    func evaluateAccess(verb: String, type: ResourceType, namespace: String, name: String, subresource: String) async -> Result<AccessReview, Error> {
        var parameters = type.requestParameters.objectValue ?? [:]
        parameters["verb"] = .string(verb.trimmingCharacters(in: .whitespacesAndNewlines))
        let normalizedNamespace = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSubresource = subresource.trimmingCharacters(in: .whitespacesAndNewlines)
        if type.namespaced { parameters["namespace"] = .string(normalizedNamespace) }
        if !normalizedName.isEmpty { parameters["name"] = .string(normalizedName) }
        if !normalizedSubresource.isEmpty { parameters["subresource"] = .string(normalizedSubresource) }
        do {
            let review = try decode((try await client.request("rbac.check", parameters: .object(parameters))).result, as: AccessReview.self)
            return .success(review)
        } catch {
            return .failure(error)
        }
    }

    func inspectEffectiveRBAC(subjectKind: String, subjectName: String, subjectNamespace: String, bindingNamespace: String) async -> EffectiveRBACAnalysis? {
        switch await inspectEffectiveRBACResult(
            subjectKind: subjectKind,
            subjectName: subjectName,
            subjectNamespace: subjectNamespace,
            bindingNamespace: bindingNamespace
        ) {
        case .success(let analysis):
            return analysis
        case .failure(let error):
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func inspectEffectiveRBACResult(subjectKind: String, subjectName: String, subjectNamespace: String, bindingNamespace: String) async -> Result<EffectiveRBACAnalysis, Error> {
        var parameters: [String: JSONValue] = [
            "subjectKind": .string(subjectKind.trimmingCharacters(in: .whitespacesAndNewlines)),
            "subjectName": .string(subjectName.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        let normalizedSubjectNamespace = subjectNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBindingNamespace = bindingNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedSubjectNamespace.isEmpty { parameters["subjectNamespace"] = .string(normalizedSubjectNamespace) }
        if !normalizedBindingNamespace.isEmpty { parameters["bindingNamespace"] = .string(normalizedBindingNamespace) }
        do {
            return .success(try decode((try await client.request("rbac.effective", parameters: .object(parameters))).result, as: EffectiveRBACAnalysis.self))
        } catch {
            return .failure(error)
        }
    }

    func updateScaleAccess() async {
        guard let type = selectedResourceType, let resource = selectedScalableResource else {
            scaleAccessGeneration &+= 1
            scaleAccess = nil
            isCheckingScaleAccess = false
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: resource, additional: ["verb": .string("patch")]),
            failurePrefix: "K9k could not verify scale permission",
            generation: \.scaleAccessGeneration,
            result: \.scaleAccess,
            checking: \.isCheckingScaleAccess
        )
    }

    func updateRestartAccess() async {
        guard let type = selectedResourceType, let resource = selectedRestartableResource else {
            restartAccessGeneration &+= 1
            restartAccess = nil
            isCheckingRestartAccess = false
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: resource, additional: ["verb": .string("patch")]),
            failurePrefix: "K9k could not verify restart permission",
            generation: \.restartAccessGeneration,
            result: \.restartAccess,
            checking: \.isCheckingRestartAccess
        )
    }

    func updateRollbackAccess() async {
        guard let source = selectedRollbackSource else {
            rollbackAccessGeneration &+= 1
            rollbackAccess = nil
            isCheckingRollbackAccess = false
            return
        }
        await performAccessCheck(
            parameters: .object([
                "verb": .string("update"), "gvr": .string(source.deploymentType.gvr),
                "namespace": .string(source.namespace), "name": .string(source.deployment),
            ]),
            failurePrefix: "K9k could not verify permission to roll back this Deployment",
            generation: \.rollbackAccessGeneration,
            result: \.rollbackAccess,
            checking: \.isCheckingRollbackAccess
        )
    }

    func updateCronJobTriggerAccess() async {
        guard let resource = selectedCronJobResource, let namespace = resource.namespace else {
            cronJobTriggerAccessGeneration &+= 1
            cronJobTriggerAccess = nil
            return
        }
        await performAccessCheck(
            parameters: .object([
                "verb": .string("create"), "gvr": .string("batch/v1/jobs"),
                "namespace": .string(namespace),
            ]),
            failurePrefix: "K9k could not verify permission to create a Job",
            generation: \.cronJobTriggerAccessGeneration,
            result: \.cronJobTriggerAccess
        )
    }

    func updateNodePatchAccess() async {
        guard let type = selectedResourceType, let node = selectedNodeResource else {
            nodePatchAccessGeneration &+= 1
            nodePatchAccess = nil
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: node, additional: ["verb": .string("patch")]),
            failurePrefix: "K9k could not verify node patch permission",
            generation: \.nodePatchAccessGeneration,
            result: \.nodePatchAccess
        )
    }

    func updateNodeDrainAccess() async {
        guard selectedNodeResource != nil else {
            nodeDrainAccessGeneration &+= 1
            nodeDrainAccess = nil
            return
        }
        // In Kubernetes RBAC, pods/eviction belongs to the core ("") API group.
        await performAccessCheck(
            parameters: .object([
                "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                "subresource": .string("eviction"), "namespaced": .bool(true), "verb": .string("create"),
            ]),
            failurePrefix: "K9k could not verify Pod eviction permission",
            generation: \.nodeDrainAccessGeneration,
            result: \.nodeDrainAccess
        )
    }

    func updateNodeShellAccess(for target: NodeShellTarget) async {
        await performAccessCheck(
            parameters: .object([
                "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                "namespaced": .bool(true), "namespace": .string(target.namespace), "name": .string(target.pod),
                "verb": .string("create"), "subresource": .string("exec"),
            ]),
            failurePrefix: "K9k could not verify node-shell exec permission",
            generation: \.nodeShellAccessGeneration,
            result: \.nodeShellAccess
        )
    }

    func updateExecAccess() async {
        guard let type = selectedResourceType, let resource = selectedPodResource else {
            execAccessGeneration &+= 1
            execAccess = nil
            isCheckingExecAccess = false
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: resource, additional: [
                "verb": .string("create"),
                "subresource": .string("exec"),
            ]),
            failurePrefix: "K9k could not verify Pod exec permission",
            generation: \.execAccessGeneration,
            result: \.execAccess,
            checking: \.isCheckingExecAccess
        )
    }

    func podExecAccess(for resource: ResourceSummary) async -> AccessReview {
        guard resource.kind == "Pod", let namespace = resource.namespace, !namespace.isEmpty else {
            return AccessReview(allowed: false, denied: false, reason: "File transfer requires a namespaced Pod.", evaluationError: nil)
        }
        do {
            return try decode(
                (try await client.request("rbac.check", parameters: .object([
                    "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                    "namespaced": .bool(true), "namespace": .string(namespace), "name": .string(resource.name),
                    "verb": .string("create"), "subresource": .string("exec"),
                ]))).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(allowed: false, denied: false, reason: "K9k could not verify Pod exec permission: \(error.localizedDescription)", evaluationError: nil)
        }
    }

    func updateAttachAccess() async {
        guard let type = selectedResourceType, let resource = selectedPodResource else {
            attachAccessGeneration &+= 1
            attachAccess = nil
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: resource, additional: [
                "verb": .string("create"), "subresource": .string("attach"),
            ]),
            failurePrefix: "K9k could not verify Pod attach permission",
            generation: \.attachAccessGeneration,
            result: \.attachAccess
        )
    }

    func updateDebugAccess() async {
        guard let type = selectedResourceType, let resource = selectedPodResource else {
            debugAccessGeneration &+= 1
            debugAccess = nil
            return
        }
        await performAccessCheck(
            parameters: operationParameters(type: type, resource: resource, additional: [
                "verb": .string("update"), "subresource": .string("ephemeralcontainers"),
            ]),
            failurePrefix: "K9k could not verify ephemeral-container permission",
            generation: \.debugAccessGeneration,
            result: \.debugAccess
        )
    }

    @discardableResult
    func updateManifestAccess(for resource: ResourceSummary? = nil, type: ResourceType? = nil) async -> AccessReview? {
        guard let targetType = type ?? selectedResourceType,
              let targetResource = resource ?? selectedSelectedResource else {
            manifestAccessGeneration &+= 1
            manifestAccess = nil
            isCheckingManifestAccess = false
            return nil
        }
        return await performAccessCheck(
            parameters: operationParameters(type: targetType, resource: targetResource, additional: ["verb": .string("patch")]),
            failurePrefix: "K9k could not verify manifest edit permission",
            generation: \.manifestAccessGeneration,
            result: \.manifestAccess,
            checking: \.isCheckingManifestAccess
        )
    }

    /// Sheet-local `patch` SelfSubjectAccessReview for `ManifestEditorView` so
    /// concurrent browser selection changes never clobber an open editor's access state.
    func manifestEditAccess(type: ResourceType, resource: ResourceSummary) async -> AccessReview {
        do {
            return try decode(
                (try await client.request(
                    "rbac.check",
                    parameters: operationParameters(type: type, resource: resource, additional: ["verb": .string("patch")])
                )).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(
                allowed: false,
                denied: false,
                reason: "K9k could not verify manifest edit permission: \(error.localizedDescription)",
                evaluationError: nil
            )
        }
    }

    /// Sheet-local `pods/portforward` SelfSubjectAccessReview.
    func portForwardAccess(for resource: ResourceSummary) async -> AccessReview {
        guard (resource.kind == "Pod" || resource.kind == "Service"),
              let namespace = resource.namespace,
              !namespace.isEmpty else {
            return AccessReview(
                allowed: false,
                denied: false,
                reason: "Port forwarding requires a namespaced Pod or Service.",
                evaluationError: nil
            )
        }
        var params: [String: JSONValue] = [
            "group": .string(""),
            "version": .string("v1"),
            "resource": .string("pods"),
            "namespaced": .bool(true),
            "namespace": .string(namespace),
            "verb": .string("create"),
            "subresource": .string("portforward"),
        ]
        if resource.kind == "Pod" {
            params["name"] = .string(resource.name)
        }
        do {
            return try decode(
                (try await client.request("rbac.check", parameters: .object(params))).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(
                allowed: false,
                denied: false,
                reason: "K9k could not verify port-forward permission: \(error.localizedDescription)",
                evaluationError: nil
            )
        }
    }

    func scaleAccess(for resource: ResourceSummary, type: ResourceType) async -> AccessReview {
        do {
            return try decode(
                (try await client.request(
                    "rbac.check",
                    parameters: operationParameters(type: type, resource: resource, additional: ["verb": .string("patch")])
                )).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(allowed: false, denied: false, reason: "K9k could not verify scale permission: \(error.localizedDescription)", evaluationError: nil)
        }
    }

    func podAttachAccess(for resource: ResourceSummary) async -> AccessReview {
        guard resource.kind == "Pod", let namespace = resource.namespace, !namespace.isEmpty else {
            return AccessReview(allowed: false, denied: false, reason: "Attach requires a namespaced Pod.", evaluationError: nil)
        }
        do {
            return try decode(
                (try await client.request("rbac.check", parameters: .object([
                    "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                    "namespaced": .bool(true), "namespace": .string(namespace), "name": .string(resource.name),
                    "verb": .string("create"), "subresource": .string("attach"),
                ]))).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(allowed: false, denied: false, reason: "K9k could not verify Pod attach permission: \(error.localizedDescription)", evaluationError: nil)
        }
    }

    func podDebugAccess(for resource: ResourceSummary) async -> AccessReview {
        guard resource.kind == "Pod", let namespace = resource.namespace, !namespace.isEmpty else {
            return AccessReview(allowed: false, denied: false, reason: "Debug containers require a namespaced Pod.", evaluationError: nil)
        }
        do {
            return try decode(
                (try await client.request("rbac.check", parameters: .object([
                    "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                    "namespaced": .bool(true), "namespace": .string(namespace), "name": .string(resource.name),
                    "verb": .string("update"), "subresource": .string("ephemeralcontainers"),
                ]))).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(allowed: false, denied: false, reason: "K9k could not verify ephemeral-container permission: \(error.localizedDescription)", evaluationError: nil)
        }
    }

    func nodeDrainAccessReview() async -> AccessReview {
        do {
            return try decode(
                (try await client.request("rbac.check", parameters: .object([
                    "group": .string(""), "version": .string("v1"), "resource": .string("pods"),
                    "subresource": .string("eviction"), "namespaced": .bool(true), "verb": .string("create"),
                ]))).result,
                as: AccessReview.self
            )
        } catch {
            return AccessReview(allowed: false, denied: false, reason: "K9k could not verify Pod eviction permission: \(error.localizedDescription)", evaluationError: nil)
        }
    }
}
