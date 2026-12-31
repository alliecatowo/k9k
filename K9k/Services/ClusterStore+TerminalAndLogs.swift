import Foundation

extension ClusterStore {
    func resolveNodeShell(node: String, namespace: String, daemonSet: String, container: String) async -> NodeShellTarget? {
        guard !isShutDown && !Task.isCancelled else { return nil }
        guard !isReadOnly else {
            errorMessage = "Disable read-only mode before opening a node shell."
            return nil
        }
        let ctxGeneration = contextGeneration
        do {
            let target = try decode(
                (try await client.request("node.shell.resolve", parameters: .object([
                    "node": .string(node), "namespace": .string(namespace),
                    "daemonSet": .string(daemonSet), "container": .string(container)
                ]))).result,
                as: NodeShellTarget.self
            )
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return nil }
            await updateNodeShellAccess(for: target)
            guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return nil }
            guard nodeShellAccess?.allowed == true else {
                errorMessage = nodeShellAccess?.reason ?? "The active Kubernetes identity is not authorized to exec into the configured node shell Pod."
                return nil
            }
            return target
        } catch {
            if !isShutDown && ctxGeneration == contextGeneration { errorMessage = error.localizedDescription }
            return nil
        }
    }

    func openNodeShell(target: NodeShellTarget, command: [String]) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, !command.isEmpty else { return }
        let ctxGeneration = contextGeneration
        execDiagnostic = nil
        guard let verifiedTarget = await resolveNodeShell(
            node: target.node, namespace: target.namespace,
            daemonSet: target.daemonSet, container: target.container
        ) else { return }
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        await closeExec()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecStreamID = streamID
        let client = self.client
        let params: JSONValue = .object([
            "streamID": .string(streamID), "namespace": .string(verifiedTarget.namespace), "pod": .string(verifiedTarget.pod),
            "container": .string(verifiedTarget.container), "command": .array(command.map(JSONValue.string)),
            "tty": .bool(true), "stdin": .bool(true),
            "initialColumns": .number(Double(terminalColumns)), "initialRows": .number(Double(terminalRows))
        ])
        await settleExecOpen(operation: "exec.open", parameters: params, streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    func openExec(for resource: ResourceSummary, command: [String], container: String? = nil) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, resource.kind == "Pod", let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        execDiagnostic = nil
        await updateExecAccess()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        guard canOpenExec else {
            errorMessage = execAccess?.reason ?? "The active Kubernetes identity is not authorized to open an exec session for this Pod."
            return
        }
        await closeExec()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecStreamID = streamID
        var parameters: [String: JSONValue] = [
            "streamID": .string(streamID),
            "namespace": .string(namespace),
            "pod": .string(resource.name),
            "command": .array(command.map(JSONValue.string)),
            "tty": .bool(true),
            "stdin": .bool(true),
            "initialColumns": .number(Double(terminalColumns)),
            "initialRows": .number(Double(terminalRows))
        ]
        if let container, !container.isEmpty { parameters["container"] = .string(container) }
        await settleExecOpen(operation: "exec.open", parameters: .object(parameters), streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    func openAttach(for resource: ResourceSummary, container: String? = nil) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, resource.kind == "Pod", let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        execDiagnostic = nil
        await updateAttachAccess()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        guard canOpenAttach else {
            errorMessage = attachAccess?.reason ?? "The active Kubernetes identity is not authorized to attach to this Pod."
            return
        }
        await closeExec()
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecStreamID = streamID
        var parameters: [String: JSONValue] = [
            "streamID": .string(streamID), "namespace": .string(namespace), "pod": .string(resource.name),
            "tty": .bool(true), "stdin": .bool(true), "initialColumns": .number(Double(terminalColumns)), "initialRows": .number(Double(terminalRows))
        ]
        if let container, !container.isEmpty { parameters["container"] = .string(container) }
        await settleExecOpen(operation: "attach.open", parameters: .object(parameters), streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    private func settleExecOpen(
        operation: String,
        parameters: JSONValue,
        streamID: String,
        ctxGeneration: Int,
        client: CoreClient
    ) async {
        let result = await Task { @MainActor in
            try await client.request(operation, parameters: parameters)
        }.result
        let owned = !isShutDown && !Task.isCancelled && ctxGeneration == contextGeneration && activeExecStreamID == streamID
        switch result {
        case .success:
            if !owned {
                if activeExecStreamID == streamID { activeExecStreamID = nil }
                if !isShutDown {
                    await Task { @MainActor in await client.cancel(streamID: streamID) }.value
                }
            }
        case .failure(let error):
            if activeExecStreamID == streamID {
                activeExecStreamID = nil
                if !isShutDown && !Task.isCancelled && ctxGeneration == contextGeneration && !(error is CancellationError) {
                    execDiagnostic = error.localizedDescription
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func sendExecInput(_ data: Data) async {
        guard !isShutDown, let activeExecStreamID, !data.isEmpty else { return }
        do {
            _ = try await client.request("exec.stdin", parameters: .object([
                "streamID": .string(activeExecStreamID),
                "dataBase64": .string(data.base64EncodedString())
            ]))
        } catch {
            if !isShutDown { errorMessage = error.localizedDescription }
        }
    }

    func resizeExec(columns: Int, rows: Int) async {
        guard columns > 0, rows > 0 else { return }
        terminalColumns = columns
        terminalRows = rows
        guard !isShutDown, let activeExecStreamID else { return }
        do {
            _ = try await client.request("exec.resize", parameters: .object([
                "streamID": .string(activeExecStreamID),
                "columns": .number(Double(columns)),
                "rows": .number(Double(rows))
            ]))
        } catch {
            if !isShutDown { errorMessage = error.localizedDescription }
        }
    }

    func setTerminalOutputSink(_ sink: @escaping (Data) -> Void) {
        terminalOutputSink = sink
    }

    func clearTerminalOutputSink() {
        terminalOutputSink = nil
    }

    func closeExec() async {
        let streamID = activeExecStreamID
        activeExecStreamID = nil
        if let streamID, !isShutDown { await client.cancel(streamID: streamID) }
    }

    // MARK: - Multi-Window Session-Scoped Exec

    func streamID(forExecSession sessionID: UUID) -> String? {
        activeExecSessions[sessionID]
    }

    func diagnostic(forExecSession sessionID: UUID) -> String? {
        execSessionDiagnostics[sessionID]
    }

    func setTerminalOutputSink(for sessionID: UUID, _ sink: @escaping (Data) -> Void) {
        execOutputSinks[sessionID] = sink
    }

    func clearTerminalOutputSink(for sessionID: UUID) {
        execOutputSinks.removeValue(forKey: sessionID)
    }

    func openNodeShell(sessionID: UUID, target: NodeShellTarget, command: [String]) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, !command.isEmpty else { return }
        let ctxGeneration = contextGeneration
        execSessionDiagnostics.removeValue(forKey: sessionID)
        guard let verifiedTarget = await resolveNodeShell(
            node: target.node, namespace: target.namespace,
            daemonSet: target.daemonSet, container: target.container
        ) else {
            execSessionDiagnostics[sessionID] = errorMessage
            return
        }
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        await closeExec(sessionID: sessionID)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecSessions[sessionID] = streamID
        let params: JSONValue = .object([
            "streamID": .string(streamID),
            "namespace": .string(verifiedTarget.namespace),
            "pod": .string(verifiedTarget.pod),
            "container": .string(verifiedTarget.container),
            "command": .array(command.map(JSONValue.string)),
            "tty": .bool(true),
            "stdin": .bool(true),
            "initialColumns": .number(Double(terminalColumns)),
            "initialRows": .number(Double(terminalRows)),
        ])
        await settleSessionExecOpen(sessionID: sessionID, operation: "exec.open", parameters: params, streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    func openExec(sessionID: UUID, for resource: ResourceSummary, command: [String], container: String? = nil) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, resource.kind == "Pod", let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        execSessionDiagnostics.removeValue(forKey: sessionID)
        let access = await podExecAccess(for: resource)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        guard access.allowed else {
            execSessionDiagnostics[sessionID] = access.reason ?? "The active Kubernetes identity is not authorized to open an exec session for this Pod."
            return
        }
        await closeExec(sessionID: sessionID)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecSessions[sessionID] = streamID
        var parameters: [String: JSONValue] = [
            "streamID": .string(streamID),
            "namespace": .string(namespace),
            "pod": .string(resource.name),
            "command": .array(command.map(JSONValue.string)),
            "tty": .bool(true),
            "stdin": .bool(true),
            "initialColumns": .number(Double(terminalColumns)),
            "initialRows": .number(Double(terminalRows)),
        ]
        if let container, !container.isEmpty { parameters["container"] = .string(container) }
        await settleSessionExecOpen(sessionID: sessionID, operation: "exec.open", parameters: .object(parameters), streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    func openAttach(sessionID: UUID, for resource: ResourceSummary, container: String? = nil) async {
        guard !isShutDown && !Task.isCancelled, !isReadOnly, resource.kind == "Pod", let namespace = resource.namespace else { return }
        let ctxGeneration = contextGeneration
        execSessionDiagnostics.removeValue(forKey: sessionID)
        let access = await podAttachAccess(for: resource)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        guard access.allowed else {
            execSessionDiagnostics[sessionID] = access.reason ?? "The active Kubernetes identity is not authorized to attach to this Pod."
            return
        }
        await closeExec(sessionID: sessionID)
        guard !isShutDown && !Task.isCancelled, ctxGeneration == contextGeneration else { return }
        let streamID = UUID().uuidString
        activeExecSessions[sessionID] = streamID
        var parameters: [String: JSONValue] = [
            "streamID": .string(streamID),
            "namespace": .string(namespace),
            "pod": .string(resource.name),
            "tty": .bool(true),
            "stdin": .bool(true),
            "initialColumns": .number(Double(terminalColumns)),
            "initialRows": .number(Double(terminalRows)),
        ]
        if let container, !container.isEmpty { parameters["container"] = .string(container) }
        await settleSessionExecOpen(sessionID: sessionID, operation: "attach.open", parameters: .object(parameters), streamID: streamID, ctxGeneration: ctxGeneration, client: client)
    }

    private func settleSessionExecOpen(
        sessionID: UUID,
        operation: String,
        parameters: JSONValue,
        streamID: String,
        ctxGeneration: Int,
        client: CoreClient
    ) async {
        let result = await Task { @MainActor in
            try await client.request(operation, parameters: parameters)
        }.result
        let owned = !isShutDown && !Task.isCancelled && ctxGeneration == contextGeneration && activeExecSessions[sessionID] == streamID
        switch result {
        case .success:
            if !owned {
                if activeExecSessions[sessionID] == streamID { activeExecSessions.removeValue(forKey: sessionID) }
                if !isShutDown {
                    await Task { @MainActor in await client.cancel(streamID: streamID) }.value
                }
            }
        case .failure(let error):
            if activeExecSessions[sessionID] == streamID {
                activeExecSessions.removeValue(forKey: sessionID)
                if !isShutDown && !Task.isCancelled && ctxGeneration == contextGeneration && !(error is CancellationError) {
                    execSessionDiagnostics[sessionID] = error.localizedDescription
                }
            }
        }
    }

    func sendExecInput(_ data: Data, sessionID: UUID) async {
        guard !isShutDown, let streamID = activeExecSessions[sessionID], !data.isEmpty else { return }
        do {
            _ = try await client.request("exec.stdin", parameters: .object([
                "streamID": .string(streamID),
                "dataBase64": .string(data.base64EncodedString()),
            ]))
        } catch {
            if !isShutDown { execSessionDiagnostics[sessionID] = error.localizedDescription }
        }
    }

    func resizeExec(columns: Int, rows: Int, sessionID: UUID) async {
        guard columns > 0, rows > 0 else { return }
        terminalColumns = columns
        terminalRows = rows
        guard !isShutDown, let streamID = activeExecSessions[sessionID] else { return }
        do {
            _ = try await client.request("exec.resize", parameters: .object([
                "streamID": .string(streamID),
                "columns": .number(Double(columns)),
                "rows": .number(Double(rows)),
            ]))
        } catch {
            if !isShutDown { execSessionDiagnostics[sessionID] = error.localizedDescription }
        }
    }

    func closeExec(sessionID: UUID) async {
        guard let streamID = activeExecSessions.removeValue(forKey: sessionID) else { return }
        if !isShutDown { await client.cancel(streamID: streamID) }
    }

    @discardableResult
    func openLogs(for resource: ResourceSummary, container: String = "", previous: Bool = false, timestamps: Bool = true, follow: Bool = true, tailLines: Int = 500, sinceSeconds: Int? = nil) async -> Int? {
        guard !isShutDown && !Task.isCancelled else { return nil }
        guard resource.kind == "Pod", let namespace = resource.namespace else { return nil }
        guard (1...10_000).contains(tailLines) else {
            logDiagnostic = OperationalDiagnostic.forLogs(
                CoreError(code: "invalid_params", message: "Log history must be between 1 and 10,000 lines."),
                resource: resource, container: container, previous: previous
            )
            return nil
        }
        if let sinceSeconds, !(1...(31 * 24 * 60 * 60)).contains(sinceSeconds) {
            logDiagnostic = OperationalDiagnostic.forLogs(
                CoreError(code: "invalid_params", message: "Log history duration must be between 1 second and 31 days."),
                resource: resource, container: container, previous: previous
            )
            return nil
        }
        logGeneration &+= 1
        let generation = logGeneration
        let ctxGeneration = contextGeneration
        let previousStreamID = activeLogStreamID
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogBatch.removeAll()
        activeLogStreamID = nil
        activeLogStreamCompleted = false
        logLines = []
        droppedLogLineCount = 0
        appendedLogLineCount = 0
        logDiagnostic = nil
        isLoadingLogs = true
        lastLogTarget = (resource: resource, container: container, previous: previous)
        if let previousStreamID { await client.cancel(streamID: previousStreamID) }
        guard !isShutDown && !Task.isCancelled, generation == logGeneration, ctxGeneration == contextGeneration else { return nil }
        let streamID = UUID().uuidString
        activeLogStreamID = streamID
        var parameters: [String: JSONValue] = [
            "streamID": .string(streamID), "namespace": .string(namespace), "pod": .string(resource.name), "container": .string(container), "previous": .bool(previous), "follow": .bool(follow), "timestamps": .bool(timestamps), "tailLines": .number(Double(tailLines)),
        ]
        if let sinceSeconds { parameters["sinceSeconds"] = .number(Double(sinceSeconds)) }

        let client = self.client
        let openParameters = JSONValue.object(parameters)
        let result = await Task { @MainActor in
            try await client.request("logs.open", parameters: openParameters)
        }.result
        let owned = generation == logGeneration
            && ctxGeneration == contextGeneration
            && (activeLogStreamID == streamID || activeLogStreamCompleted)
        let callerCancelled = Task.isCancelled
        switch result {
        case .success:
            if owned, !callerCancelled, !isShutDown {
                isLoadingLogs = false
                return generation
            }
            if activeLogStreamID == streamID {
                activeLogStreamID = nil
                isLoadingLogs = false
            }
            if !activeLogStreamCompleted, !isShutDown {
                await Task { @MainActor in await client.cancel(streamID: streamID) }.value
            }
            return nil
        case let .failure(error):
            guard owned else { return nil }
            if activeLogStreamID == streamID { activeLogStreamID = nil }
            isLoadingLogs = false
            if !(error is CancellationError), !callerCancelled, !isShutDown {
                logDiagnostic = OperationalDiagnostic.forLogs(error, resource: resource, container: container, previous: previous)
            }
            return nil
        }
    }

    func closeLogs(ifMatching generation: Int) async {
        guard generation == logGeneration else { return }
        await closeLogs()
    }

    func closeLogs() async {
        logGeneration &+= 1
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogBatch.removeAll()
        let previousStreamID = activeLogStreamID
        activeLogStreamID = nil
        activeLogStreamCompleted = false
        isLoadingLogs = false
        logDiagnostic = nil
        lastLogTarget = nil
        if let previousStreamID, !isShutDown { await client.cancel(streamID: previousStreamID) }
    }

    func flushPendingLogLines() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard !pendingLogBatch.isEmpty else { return }
        let batch = pendingLogBatch
        pendingLogBatch.removeAll(keepingCapacity: true)
        LogLineBuffer.appendBatch(
            batch,
            to: &logLines,
            droppedCount: &droppedLogLineCount,
            appendedCount: &appendedLogLineCount,
            maximumLines: maximumLogLines
        )
    }

    func handleExecEvent(_ event: CoreEnvelope) -> Bool {
        if let eventStreamID = event.streamID,
           let sessionEntry = activeExecSessions.first(where: { $0.value == eventStreamID }) {
            let sessionID = sessionEntry.key
            if ["exec.stdout", "exec.stderr"].contains(event.type),
               let encoded = event.result?.objectValue?["dataBase64"]?.stringValue,
               let data = Data(base64Encoded: encoded) {
                execOutputSinks[sessionID]?(data)
                return true
            }
            if event.type == "exec.error" {
                let message = event.result?.objectValue?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let exitCode = event.result?.objectValue?["exitCode"]?.intValue
                let diagnostic = formatExecError(message: message, exitCode: exitCode)
                execSessionDiagnostics[sessionID] = diagnostic
                execOutputSinks[sessionID]?(Data("\r\n[k9k] \(diagnostic)\r\n".utf8))
                activeExecSessions.removeValue(forKey: sessionID)
                return true
            }
            if event.type == "exec.closed" {
                if let exitCode = event.result?.objectValue?["exitCode"]?.intValue, exitCode != 0 {
                    let diagnostic = "Process exited with status \(exitCode)."
                    execSessionDiagnostics[sessionID] = diagnostic
                    execOutputSinks[sessionID]?(Data("\r\n[k9k] \(diagnostic)\r\n".utf8))
                }
                activeExecSessions.removeValue(forKey: sessionID)
                return true
            }
            return false
        }

        guard event.streamID == activeExecStreamID else { return false }
        if ["exec.stdout", "exec.stderr"].contains(event.type),
           let encoded = event.result?.objectValue?["dataBase64"]?.stringValue,
           let data = Data(base64Encoded: encoded) {
            terminalOutputSink?(data)
            return true
        }
        if event.type == "exec.error" {
            let message = event.result?.objectValue?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let exitCode = event.result?.objectValue?["exitCode"]?.intValue
            let diagnostic = formatExecError(message: message, exitCode: exitCode)
            execDiagnostic = diagnostic
            terminalOutputSink?(Data("\r\n[k9k] \(diagnostic)\r\n".utf8))
            activeExecStreamID = nil
            return true
        }
        if event.type == "exec.closed" {
            if let exitCode = event.result?.objectValue?["exitCode"]?.intValue, exitCode != 0 {
                let diagnostic = "Process exited with status \(exitCode)."
                execDiagnostic = diagnostic
                terminalOutputSink?(Data("\r\n[k9k] \(diagnostic)\r\n".utf8))
            }
            activeExecStreamID = nil
            return true
        }
        return false
    }

    private func formatExecError(message: String?, exitCode: Int?) -> String {
        if let message, !message.isEmpty {
            if let exitCode, exitCode != 0 {
                return "\(message) (exit code \(exitCode))"
            }
            return message
        }
        if let exitCode, exitCode != 0 {
            return "Process exited with status \(exitCode)."
        }
        return "The terminal session ended with an error."
    }

    func handleLogEvent(_ event: CoreEnvelope) -> Bool {
        guard event.streamID == activeLogStreamID else { return false }
        if event.type == "logs.data", let line = event.result?.objectValue?["line"]?.stringValue {
            pendingLogBatch.append(line)
            if pendingLogBatch.count >= 128 {
                flushPendingLogLines()
            } else if logFlushTask == nil {
                logFlushTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, let self, !self.isShutDown else { return }
                    self.flushPendingLogLines()
                }
            }
            return true
        }
        if event.type == "logs.error" {
            flushPendingLogLines()
            let message = event.result?.objectValue?["message"]?.stringValue ?? "The log stream ended with an error."
            isLoadingLogs = false
            if let target = lastLogTarget {
                logDiagnostic = OperationalDiagnostic.forLogs(
                    CoreError(code: "kubernetes_error", message: message),
                    resource: target.resource, container: target.container, previous: target.previous
                )
            } else {
                errorMessage = message
            }
            return true
        }
        if event.type == "logs.closed" {
            flushPendingLogLines()
            activeLogStreamCompleted = true
            activeLogStreamID = nil
            isLoadingLogs = false
            return true
        }
        return false
    }
}
