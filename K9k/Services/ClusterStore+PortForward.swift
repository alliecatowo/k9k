import Foundation

/// Retains the user's original target so a reconnect can resolve a Service's
/// current backing Pod again instead of blindly retrying a deleted Pod name.
struct PortForwardReconnectRequest {
    let resource: ResourceSummary
    let remotePort: Int
    let localPort: Int
}

struct PortForwardSession: Sendable {
    let streamID: String
    let binding: PortForwardBinding
}

extension ClusterStore {
    func openPortForward(for resource: ResourceSummary, remotePort: Int, localPort: Int = 0) async -> ActivePortForward? {
        guard !isShutDown && !Task.isCancelled else { return nil }
        guard resource.namespace != nil else { return nil }
        guard (1...65535).contains(remotePort), (0...65535).contains(localPort) else {
            errorMessage = "Ports must be between 1 and 65535 (or use 0 for an automatic local port)."
            return nil
        }
        guard resource.kind == "Service" || resource.kind == "Pod" else { return nil }
        let ctxGeneration = contextGeneration
        let request = PortForwardReconnectRequest(resource: resource, remotePort: remotePort, localPort: localPort)
        let streamID = UUID().uuidString
        let client = self.client

        let result = await Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.startPortForward(request, streamID: streamID, shouldContinue: { [weak self] in
                guard let self else { return false }
                return !self.isShutDown && self.contextGeneration == ctxGeneration
            })
        }.result

        switch result {
        case .success(let session):
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else {
                if !isShutDown {
                    await Task { @MainActor in await client.cancel(streamID: session.streamID) }.value
                }
                return nil
            }
            let forward = ActivePortForward(
                id: UUID(),
                streamID: session.streamID,
                binding: session.binding,
                connectionState: .connected,
                sourceKind: resource.kind,
                sourceName: resource.name,
                sourceNamespace: resource.namespace
            )
            portForwardReconnectRequests[forward.id] = request
            activePortForwards.append(forward)
            return forward
        case .failure(let error):
            if !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration, !(error is CancellationError) {
                errorMessage = error.localizedDescription
            }
            return nil
        }
    }

    func startPortForward(
        _ request: PortForwardReconnectRequest,
        streamID: String = UUID().uuidString,
        shouldContinue: (() -> Bool)? = nil
    ) async throws -> (streamID: String, binding: PortForwardBinding) {
        guard let namespace = request.resource.namespace else {
            throw NSError(domain: "K9k", code: 5, userInfo: [NSLocalizedDescriptionKey: "The selected resource has no namespace for a port forward."])
        }
        let target: (podName: String, remotePort: Int)
        if request.resource.kind == "Service" {
            target = try await resolveServiceForward(request.resource, servicePort: request.remotePort)
        } else if request.resource.kind == "Pod" {
            target = (request.resource.name, request.remotePort)
        } else {
            throw NSError(domain: "K9k", code: 6, userInfo: [NSLocalizedDescriptionKey: "K9k can only port forward a Pod or Service."])
        }
        if let shouldContinue, !shouldContinue() {
            throw CancellationError()
        }
        let result = try await client.request("portforward.open", parameters: .object([
            "streamID": .string(streamID),
            "namespace": .string(namespace),
            "pod": .string(target.podName),
            "remotePort": .number(Double(target.remotePort)),
            "localPort": .number(Double(request.localPort)),
            "localAddress": .string("127.0.0.1")
        ]))
        return (streamID, try decode(result.result, as: PortForwardBinding.self))
    }

    /// Resolves Service port forwards server-side in `k9k-core` so unhydrated
    /// Services, empty selectors, and terminating Pods are handled uniformly.
    private func resolveServiceForward(_ service: ResourceSummary, servicePort: Int) async throws -> (podName: String, remotePort: Int) {
        guard let namespace = service.namespace, !namespace.isEmpty else {
            throw NSError(domain: "K9k", code: 1, userInfo: [NSLocalizedDescriptionKey: "The selected Service has no namespace for a port forward."])
        }
        let target = try decode(
            (try await client.request("portforward.resolveService", parameters: .object([
                "namespace": .string(namespace),
                "service": .string(service.name),
                "servicePort": .number(Double(servicePort)),
            ]))).result,
            as: ServiceForwardTarget.self
        )
        return (target.pod, target.targetPort)
    }

    func closePortForward(id: ActivePortForward.ID) async {
        portForwardReconnectTasks.removeValue(forKey: id)?.cancel()
        portForwardAttempts.relinquish(id)
        portForwardReconnectRequests.removeValue(forKey: id)
        guard let index = activePortForwards.firstIndex(where: { $0.id == id }) else {
            return
        }
        let forward = activePortForwards.remove(at: index)
        portForwardFailureMessages.removeValue(forKey: forward.streamID)
        if !isShutDown { await client.cancel(streamID: forward.streamID) }
    }

    func retryPortForward(id: ActivePortForward.ID) {
        guard let index = activePortForwards.firstIndex(where: { $0.id == id }),
              !activePortForwards[index].connectionState.isConnected else { return }
        portForwardReconnectTasks.removeValue(forKey: id)?.cancel()
        activePortForwards[index].connectionState = .reconnecting(attempt: 0, maximumAttempts: maximumPortForwardReconnectAttempts)
        schedulePortForwardReconnect(id: id, immediate: true)
    }

    func closeAllPortForwards() async {
        let forwards = activePortForwards
        portForwardReconnectTasks.values.forEach { $0.cancel() }
        portForwardReconnectTasks.removeAll()
        portForwardAttempts.relinquishAll()
        portForwardReconnectRequests.removeAll()
        portForwardFailureMessages.removeAll()
        activePortForwards.removeAll()
        guard !isShutDown else { return }
        for forward in forwards { await client.cancel(streamID: forward.streamID) }
    }

    func closeStreamsForContextChange() async {
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        resourceLoadGeneration &+= 1
        logGeneration &+= 1
        let resourceWatch = activeStreamID
        activeStreamID = nil
        watchStartedAt = nil

        let logStream = activeLogStreamID
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogBatch.removeAll()
        activeLogStreamID = nil
        activeLogStreamCompleted = false
        logLines = []
        droppedLogLineCount = 0
        appendedLogLineCount = 0
        isLoadingLogs = false
        logDiagnostic = nil
        lastLogTarget = nil

        let terminalStream = activeExecStreamID
        activeExecStreamID = nil
        let sessionStreams = Array(activeExecSessions.values)
        activeExecSessions.removeAll()
        execSessionDiagnostics.removeAll()

        if !isShutDown {
            if let resourceWatch { await client.cancel(streamID: resourceWatch) }
            if let logStream { await client.cancel(streamID: logStream) }
            if let terminalStream { await client.cancel(streamID: terminalStream) }
            for streamID in sessionStreams { await client.cancel(streamID: streamID) }
        }
        await closeAllPortForwards()
    }

    func schedulePortForwardReconnect(id: ActivePortForward.ID, reason: String? = nil, immediate: Bool = false) {
        guard !isShutDown && !Task.isCancelled else { return }
        guard let index = activePortForwards.firstIndex(where: { $0.id == id }),
              portForwardReconnectRequests[id] != nil else { return }
        let nextAttempt: Int
        if case let .reconnecting(attempt, _) = activePortForwards[index].connectionState {
            nextAttempt = attempt + 1
        } else {
            nextAttempt = 1
        }
        guard nextAttempt <= maximumPortForwardReconnectAttempts else {
            activePortForwards[index].connectionState = .failed(message: reason ?? "K9k could not restore this tunnel. Retry when the target is available.")
            return
        }
        activePortForwards[index].connectionState = .reconnecting(attempt: nextAttempt, maximumAttempts: maximumPortForwardReconnectAttempts)
        let delay: UInt64 = immediate ? 0 : UInt64(nextAttempt * nextAttempt) * 500_000_000
        portForwardReconnectTasks[id]?.cancel()
        let token = portForwardAttempts.supersede(id)
        portForwardReconnectTasks[id] = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: delay) }
                catch { return }
            }
            guard !Task.isCancelled, let self, !self.isShutDown else { return }
            await self.reconnectPortForward(id: id, token: token)
        }
    }

    func reconnectPortForward(id: ActivePortForward.ID, token: UUID) async {
        guard !isShutDown && !Task.isCancelled else { return }
        guard let request = portForwardReconnectRequests[id],
              activePortForwards.contains(where: { $0.id == id }) else { return }
        let ctxGeneration = contextGeneration
        let client = self.client
        let streamID = UUID().uuidString
        await portForwardAttempts.attempt(
            id,
            token: token,
            open: { [weak self] in
                guard let self else { throw CancellationError() }
                let session = try await self.startPortForward(
                    request,
                    streamID: streamID,
                    shouldContinue: { [weak self] in
                        guard let self, !self.isShutDown else { return false }
                        return self.portForwardAttempts.isCurrent(id, token: token)
                    }
                )
                return PortForwardSession(streamID: session.streamID, binding: session.binding)
            },
            abort: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isShutDown else { return }
                    await client.cancel(streamID: streamID)
                }
            },
            commit: { [weak self] session in
                guard let self,
                      !self.isShutDown,
                      ctxGeneration == self.contextGeneration,
                      let currentIndex = self.activePortForwards.firstIndex(where: { $0.id == id }) else { return false }
                let previousStreamID = self.activePortForwards[currentIndex].streamID
                self.portForwardFailureMessages.removeValue(forKey: previousStreamID)
                self.activePortForwards[currentIndex].streamID = session.streamID
                self.activePortForwards[currentIndex].binding = session.binding
                self.activePortForwards[currentIndex].connectionState = .connected
                self.portForwardReconnectTasks.removeValue(forKey: id)
                return true
            },
            fail: { [weak self] error in
                guard let self,
                      !self.isShutDown,
                      ctxGeneration == self.contextGeneration,
                      let currentIndex = self.activePortForwards.firstIndex(where: { $0.id == id }) else { return }
                let message = error.localizedDescription
                if case let .reconnecting(attempt, _) = self.activePortForwards[currentIndex].connectionState,
                   attempt >= self.maximumPortForwardReconnectAttempts {
                    self.activePortForwards[currentIndex].connectionState = .failed(message: message)
                    self.portForwardReconnectTasks.removeValue(forKey: id)
                } else {
                    self.schedulePortForwardReconnect(id: id, reason: message)
                }
            },
            discard: { [weak self] session in
                guard let self, !self.isShutDown else { return }
                await client.cancel(streamID: session.streamID)
            }
        )
    }

    func handlePortForwardEvent(_ event: CoreEnvelope) -> Bool {
        if event.type == "portforward.error", let streamID = event.streamID,
           let message = event.result?.objectValue?["message"]?.stringValue {
            guard activePortForwards.contains(where: { $0.streamID == streamID }) else { return true }
            portForwardFailureMessages[streamID] = message
            return true
        }
        if event.type == "portforward.closed", let streamID = event.streamID {
            guard let forward = activePortForwards.first(where: { $0.streamID == streamID }) else { return true }
            let failureMessage = portForwardFailureMessages.removeValue(forKey: streamID)
            let reason = event.result?.objectValue?["reason"]?.stringValue ?? "completed"
            guard reason != "cancelled" else {
                activePortForwards.removeAll { $0.id == forward.id }
                portForwardReconnectRequests.removeValue(forKey: forward.id)
                portForwardReconnectTasks.removeValue(forKey: forward.id)?.cancel()
                portForwardAttempts.relinquish(forward.id)
                return true
            }
            schedulePortForwardReconnect(id: forward.id, reason: failureMessage ?? "The port-forward connection closed unexpectedly.")
            return true
        }
        return false
    }
}
