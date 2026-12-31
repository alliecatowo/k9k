import Foundation

struct RollbackSource {
    let replicaSet: ResourceSummary
    let deploymentType: ResourceType
    let namespace: String
    let deployment: String
    let revision: String?
}

extension ClusterStore {
    var selectedRollbackSource: RollbackSource? {
        guard selectedResourceType?.gvr == "apps/v1/replicasets",
              selectedResources.count == 1,
              let resource = selectedSelectedResource,
              let namespace = resource.namespace,
              let raw = resource.raw?.objectValue,
              (raw["status"]?.objectValue?["replicas"]?.intValue ?? 0) == 0,
              raw["spec"]?.objectValue?["template"]?.objectValue != nil,
              let deploymentType = resourceType(forGVR: "apps/v1/deployments")
        else { return nil }
        let owners = raw["metadata"]?.objectValue?["ownerReferences"]?.arrayValue ?? []
        guard let owner = owners.first(where: { owner in
            let value = owner.objectValue
            return value?["controller"]?.boolValue == true &&
                value?["apiVersion"]?.stringValue == "apps/v1" &&
                value?["kind"]?.stringValue == "Deployment" &&
                !(value?["name"]?.stringValue ?? "").isEmpty
        })?.objectValue,
        let deployment = owner["name"]?.stringValue else { return nil }
        let revision = raw["metadata"]?.objectValue?["annotations"]?.objectValue?["deployment.kubernetes.io/revision"]?.stringValue
        return RollbackSource(replicaSet: resource, deploymentType: deploymentType, namespace: namespace, deployment: deployment, revision: revision)
    }

    func deleteSelected() async {
        await deleteResources(ids: selectedResources)
    }

    func deleteResources(ids: Set<ResourceSummary.ID>) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, let type = selectedResourceType else { return }
        let ctxGeneration = contextGeneration
        let targets = resources.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }

        let updatesSelectionAccess = (ids == selectedResources)
        if updatesSelectionAccess {
            await updateDeleteAccess()
            guard !isShutDown && !Task.isCancelled,
                  ctxGeneration == contextGeneration,
                  selectedResourceType == type,
                  selectedResources == ids else { return }
            guard canDeleteSelected else {
                errorMessage = deleteAccess?.reason ?? "The active Kubernetes identity is not authorized to delete this resource."
                return
            }
        } else {
            for resource in targets {
                let result = await evaluateAccess(
                    verb: "delete",
                    type: type,
                    namespace: type.namespaced ? (resource.namespace ?? "") : "",
                    name: resource.name,
                    subresource: ""
                )
                guard !isShutDown && !Task.isCancelled,
                      ctxGeneration == contextGeneration,
                      selectedResourceType == type else { return }
                switch result {
                case .success(let review):
                    guard review.allowed else {
                        errorMessage = review.reason ?? "The active Kubernetes identity is not authorized to delete \(resource.kind) “\(resource.name)”."
                        return
                    }
                case .failure(let error):
                    errorMessage = "K9k could not verify delete permission: \(error.localizedDescription)"
                    return
                }
            }
        }
        do {
            for resource in targets {
                var extra: [String: JSONValue] = ["confirm": .bool(true)]
                if !resource.uid.isEmpty { extra["expectedUID"] = .string(resource.uid) }
                _ = try await client.request("resource.delete", parameters: operationParameters(type: type, resource: resource, additional: extra))
                guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func scaleSelected(to replicas: Int) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, let type = selectedResourceType, let resource = selectedScalableResource else { return }
        guard replicas >= 0 else {
            errorMessage = "Replica count cannot be negative."
            return
        }
        let ctxGeneration = contextGeneration
        await updateScaleAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedResourceType == type,
              selectedScalableResource?.id == resource.id else { return }
        guard canScaleSelected else {
            errorMessage = scaleAccess?.reason ?? "The active Kubernetes identity is not authorized to scale this workload."
            return
        }
        do {
            var extra: [String: JSONValue] = ["replicas": .number(Double(replicas))]
            if !resource.uid.isEmpty { extra["expectedUID"] = .string(resource.uid) }
            _ = try await client.request("resource.scale", parameters: operationParameters(type: type, resource: resource, additional: extra))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func restartSelected() async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, let type = selectedResourceType, let resource = selectedRestartableResource else { return }
        let ctxGeneration = contextGeneration
        await updateRestartAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedResourceType == type,
              selectedRestartableResource?.id == resource.id else { return }
        guard canRestartSelected else {
            errorMessage = restartAccess?.reason ?? "The active Kubernetes identity is not authorized to restart this workload."
            return
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let patch: JSONValue = .object([
            "spec": .object([
                "template": .object([
                    "metadata": .object([
                        "annotations": .object(["kubectl.kubernetes.io/restartedAt": .string(timestamp)])
                    ])
                ])
            ])
        ])
        do {
            var extra: [String: JSONValue] = ["patch": patch]
            if !resource.uid.isEmpty { extra["expectedUID"] = .string(resource.uid) }
            _ = try await client.request("resource.patch", parameters: operationParameters(type: type, resource: resource, additional: extra))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func rollbackSelected() async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, let source = selectedRollbackSource else { return }
        let ctxGeneration = contextGeneration
        await updateRollbackAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedRollbackSource?.replicaSet.id == source.replicaSet.id else { return }
        guard canRollbackSelected else {
            errorMessage = rollbackAccess?.reason ?? "The active Kubernetes identity is not authorized to roll back this Deployment."
            return
        }
        do {
            _ = try await client.request("deployment.rollback", parameters: .object([
                "namespace": .string(source.namespace),
                "replicaSet": .string(source.replicaSet.name),
                "expectedRSUID": .string(source.replicaSet.uid),
                "confirm": .bool(true),
            ]))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func loadRolloutHistory(for resource: ResourceSummary, type: ResourceType) async {
        guard !isShutDown && !Task.isCancelled, let namespace = resource.namespace, !namespace.isEmpty else { return }
        rolloutHistoryGeneration &+= 1
        let generation = rolloutHistoryGeneration
        let ctxGeneration = contextGeneration
        rolloutHistoryResourceID = resource.id
        isLoadingRolloutHistory = true
        rolloutDiagnostic = nil
        rolloutRollbackDiagnostic = nil
        defer {
            if generation == rolloutHistoryGeneration { isLoadingRolloutHistory = false }
        }
        do {
            let loaded = try decode(
                (try await client.request("rollout.history", parameters: .object([
                    "group": .string(type.group),
                    "version": .string(type.version),
                    "resource": .string(type.resource),
                    "namespace": .string(namespace),
                    "name": .string(resource.name),
                    "expectedUID": .string(resource.uid),
                ]))).result,
                as: RolloutHistory.self
            )
            guard !isShutDown && !Task.isCancelled, generation == rolloutHistoryGeneration, ctxGeneration == contextGeneration else { return }
            rolloutHistory = loaded
            rolloutDiagnostic = nil
        } catch is CancellationError {
            return
        } catch {
            guard !isShutDown && !Task.isCancelled, generation == rolloutHistoryGeneration, ctxGeneration == contextGeneration else { return }
            rolloutHistory = nil
            rolloutDiagnostic = OperationalDiagnostic.forRolloutHistory(error, type: type, resource: resource)
        }
    }

    func rollbackDeploymentRevision(_ revision: RolloutRevision, history: RolloutHistory) async -> Bool {
        rolloutRollbackDiagnostic = nil
        guard !isShutDown && !Task.isCancelled else { return false }
        guard !isReadOnly else {
            rolloutRollbackDiagnostic = OperationalDiagnostic.forRolloutRollback(
                CoreError(code: "read_only", message: "Disable Read-only Mode before rolling back Deployment \(history.workloadName)."),
                history: history
            )
            return false
        }
        guard history.workloadKind == "Deployment",
              revision.kind == "ReplicaSet",
              !revision.active,
              revision.rollbackEligible,
              !revision.uid.isEmpty,
              let deploymentType = resourceType(forGVR: "apps/v1/deployments")
        else { return false }
        let ctxGeneration = contextGeneration
        do {
            let access = try decode(
                (try await client.request("rbac.check", parameters: .object([
                    "verb": .string("update"), "gvr": .string(deploymentType.gvr),
                    "namespace": .string(history.namespace), "name": .string(history.workloadName),
                ]))).result,
                as: AccessReview.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return false }
            guard access.allowed else {
                rolloutRollbackDiagnostic = OperationalDiagnostic.forRolloutRollback(
                    CoreError(code: "forbidden", message: access.reason ?? "The active Kubernetes identity is not authorized to update Deployment \(history.workloadName)."),
                    history: history
                )
                return false
            }
            _ = try await client.request("deployment.rollback", parameters: .object([
                "namespace": .string(history.namespace),
                "replicaSet": .string(revision.name),
                "expectedRSUID": .string(revision.uid),
                "confirm": .bool(true),
            ]))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return false }
            await loadResources()
            if let current = resource(for: rolloutHistoryResourceID) {
                await loadRolloutHistory(for: current, type: deploymentType)
            } else {
                rolloutHistory = nil
                rolloutHistoryResourceID = nil
            }
            return true
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration {
                rolloutRollbackDiagnostic = OperationalDiagnostic.forRolloutRollback(error, history: history)
            }
            return false
        }
    }

    func triggerSelectedCronJob() async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, let resource = selectedCronJobResource, let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        await updateCronJobTriggerAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedCronJobResource?.id == resource.id else { return }
        guard canTriggerSelectedCronJob else {
            errorMessage = cronJobTriggerAccess?.reason ?? "The active Kubernetes identity is not authorized to create Jobs from this CronJob."
            return
        }
        do {
            let envelope = try await client.request("cronjob.trigger", parameters: .object([
                "namespace": .string(namespace), "cronJob": .string(resource.name), "confirm": .bool(true),
            ]))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            if let triggered = try? decode(envelope.result, as: CronJobTriggerResult.self) {
                lastTriggeredJobName = triggered.job
            }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func setSelectedNodeUnschedulable(_ unschedulable: Bool) async {
        guard !isShutDown && !Task.isCancelled, let type = selectedResourceType, let node = selectedNodeResource, !isReadOnly else { return }
        let ctxGeneration = contextGeneration
        await updateNodePatchAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedResourceType == type,
              selectedNodeResource?.id == node.id else { return }
        guard canPatchSelectedNode else {
            errorMessage = nodePatchAccess?.reason ?? "The active Kubernetes identity is not authorized to cordon this node."
            return
        }
        do {
            var extra: [String: JSONValue] = ["patch": .object(["spec": .object(["unschedulable": .bool(unschedulable)])])]
            if !node.uid.isEmpty { extra["expectedUID"] = .string(node.uid) }
            _ = try await client.request("resource.patch", parameters: operationParameters(type: type, resource: node, additional: extra))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func drainSelectedNode(deleteEmptyDirData: Bool) async {
        guard !isShutDown && !Task.isCancelled, let node = selectedNodeResource, !isReadOnly else { return }
        let ctxGeneration = contextGeneration
        await updateNodeDrainAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedNodeResource?.id == node.id else { return }
        guard canDrainSelectedNode else {
            errorMessage = nodeDrainAccess?.reason ?? "The active Kubernetes identity is not authorized to evict Pods."
            return
        }
        do {
            let result = try decode(
                (try await client.request("node.drain", parameters: .object([
                    "node": .string(node.name), "ignoreDaemonSets": .bool(true),
                    "deleteEmptyDirData": .bool(deleteEmptyDirData), "confirm": .bool(true)
                ]))).result,
                as: NodeDrainResult.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            nodeDrainResult = result
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    func createDebugContainer(for resource: ResourceSummary, image: String, targetContainer: String) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, resource.kind == "Pod", let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        await updateDebugAccess()
        guard !isShutDown && !Task.isCancelled,
              ctxGeneration == contextGeneration,
              selectedPodResource?.id == resource.id else { return }
        guard canDebugSelectedPod else {
            errorMessage = debugAccess?.reason ?? "The active Kubernetes identity is not authorized to add an ephemeral container."
            return
        }
        do {
            let result = try decode(
                (try await client.request("pod.debug", parameters: .object([
                    "namespace": .string(namespace), "pod": .string(resource.name), "targetContainer": .string(targetContainer),
                    "image": .string(image), "confirm": .bool(true)
                ]))).result,
                as: PodDebugResult.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
            debugResult = result
            await loadResources()
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
        }
    }

    // MARK: - Sheet-Local Result-Returning Workload Actions

    func scaleWorkload(_ resource: ResourceSummary, type: ResourceType, to replicas: Int) async -> Result<Void, Error> {
        guard !isShutDown && !Task.isCancelled else { return .failure(CancellationError()) }
        guard !isReadOnly else {
            return .failure(CoreError(code: "read_only", message: "Disable Read-only Mode before scaling workloads."))
        }
        guard (0...Int(Int32.max)).contains(replicas) else {
            return .failure(CoreError(code: "invalid_params", message: "Replica count must be between 0 and \(Int32.max)."))
        }
        let ctxGeneration = contextGeneration
        let review = await scaleAccess(for: resource, type: type)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
        guard review.allowed else {
            return .failure(CoreError(code: "forbidden", message: review.reason ?? "The active Kubernetes identity is not authorized to scale this workload."))
        }
        do {
            var extra: [String: JSONValue] = ["replicas": .number(Double(replicas))]
            if !resource.uid.isEmpty { extra["expectedUID"] = .string(resource.uid) }
            _ = try await client.request("resource.scale", parameters: operationParameters(type: type, resource: resource, additional: extra))
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
            await loadResources()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func drainNode(_ node: ResourceSummary, deleteEmptyDirData: Bool) async -> Result<NodeDrainResult, Error> {
        guard !isShutDown && !Task.isCancelled else { return .failure(CancellationError()) }
        guard !isReadOnly else {
            return .failure(CoreError(code: "read_only", message: "Disable Read-only Mode before draining a node."))
        }
        let ctxGeneration = contextGeneration
        let review = await nodeDrainAccessReview()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
        guard review.allowed else {
            return .failure(CoreError(code: "forbidden", message: review.reason ?? "The active Kubernetes identity is not authorized to evict Pods."))
        }
        do {
            let result = try decode(
                (try await client.request("node.drain", parameters: .object([
                    "node": .string(node.name),
                    "ignoreDaemonSets": .bool(true),
                    "deleteEmptyDirData": .bool(deleteEmptyDirData),
                    "confirm": .bool(true),
                ]))).result,
                as: NodeDrainResult.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
            nodeDrainResult = result
            await loadResources()
            return .success(result)
        } catch {
            return .failure(error)
        }
    }

    func createDebugContainerResult(for resource: ResourceSummary, image: String, targetContainer: String) async -> Result<PodDebugResult, Error> {
        guard !isShutDown && !Task.isCancelled else { return .failure(CancellationError()) }
        guard !isReadOnly else {
            return .failure(CoreError(code: "read_only", message: "Disable Read-only Mode before creating a debug container."))
        }
        guard resource.kind == "Pod", let namespace = resource.namespace, !namespace.isEmpty else {
            return .failure(CoreError(code: "invalid_params", message: "Debug containers require a namespaced Pod."))
        }
        let ctxGeneration = contextGeneration
        let review = await podDebugAccess(for: resource)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
        guard review.allowed else {
            return .failure(CoreError(code: "forbidden", message: review.reason ?? "The active Kubernetes identity is not authorized to add an ephemeral container."))
        }
        do {
            let result = try decode(
                (try await client.request("pod.debug", parameters: .object([
                    "namespace": .string(namespace),
                    "pod": .string(resource.name),
                    "targetContainer": .string(targetContainer),
                    "image": .string(image),
                    "confirm": .bool(true),
                ]))).result,
                as: PodDebugResult.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return .failure(CancellationError()) }
            debugResult = result
            await loadResources()
            return .success(result)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Shared Helm IPC Helpers

    func fetchHelmHistory(namespace: String, release: String) async throws -> HelmReleaseHistory {
        let envelope = try await client.request("helm.history", parameters: .object([
            "namespace": .string(namespace),
            "release": .string(release),
        ]))
        guard let result = envelope.result else {
            throw CoreError(code: "emptyResponse", message: "The helper returned no Helm history.")
        }
        return try decode(result, as: HelmReleaseHistory.self)
    }

    func inspectHelmRelease(
        namespace: String,
        release: String,
        storageName: String,
        revision: Int,
        includeSensitive: Bool,
        acknowledgeSensitive: Bool
    ) async throws -> HelmReleaseInspection {
        let envelope = try await client.request("helm.inspect", parameters: .object([
            "namespace": .string(namespace),
            "release": .string(release),
            "storageName": .string(storageName),
            "revision": .number(Double(revision)),
            "includeSensitive": .bool(includeSensitive),
            "acknowledgeSensitive": .bool(includeSensitive && acknowledgeSensitive),
        ]))
        guard let result = envelope.result else {
            throw CoreError(code: "emptyResponse", message: "The helper returned no Helm inspection.")
        }
        return try decode(result, as: HelmReleaseInspection.self)
    }

    func rollbackHelmRelease(
        namespace: String,
        release: String,
        targetStorageName: String,
        targetRevision: Int,
        expectedStorageName: String,
        expectedRevision: Int
    ) async throws {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before rolling back a Helm release.")
        }
        _ = try await client.request("helm.rollback", parameters: .object([
            "namespace": .string(namespace),
            "release": .string(release),
            "targetStorageName": .string(targetStorageName),
            "targetRevision": .number(Double(targetRevision)),
            "expectedStorageName": .string(expectedStorageName),
            "expectedRevision": .number(Double(expectedRevision)),
            "confirm": .bool(true),
        ]))
    }

    func uninstallHelmRelease(
        namespace: String,
        release: String,
        expectedStorageName: String,
        expectedRevision: Int,
        confirmationText: String
    ) async throws {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before uninstalling a Helm release.")
        }
        _ = try await client.request("helm.uninstall", parameters: .object([
            "namespace": .string(namespace),
            "release": .string(release),
            "expectedStorageName": .string(expectedStorageName),
            "expectedRevision": .number(Double(expectedRevision)),
            "confirmationText": .string(confirmationText),
            "confirm": .bool(true),
        ]))
    }

    func planHelmUpgrade(parameters: JSONValue) async throws -> HelmUpgradePlan {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before planning a Helm upgrade.")
        }
        let envelope = try await client.request("helm.upgrade.plan", parameters: parameters)
        guard let result = envelope.result else {
            throw CoreError(code: "emptyResponse", message: "The helper returned no Helm upgrade plan.")
        }
        return try decode(result, as: HelmUpgradePlan.self)
    }

    func upgradeHelmRelease(parameters: JSONValue) async throws {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before upgrading a Helm release.")
        }
        _ = try await client.request("helm.upgrade", parameters: parameters)
    }

    func inspectHelmRepositories(document: String) async throws -> HelmRepositoryInspection {
        let envelope = try await client.request("helm.repository.inspect", parameters: .object(["document": .string(document)]))
        guard let result = envelope.result else {
            throw CoreError(code: "emptyResponse", message: "The helper returned no repository metadata.")
        }
        return try decode(result, as: HelmRepositoryInspection.self)
    }
}
