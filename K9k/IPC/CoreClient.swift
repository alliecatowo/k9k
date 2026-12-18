import Foundation

struct CoreEnvelope: Codable {
    let version: Int
    let id: String?
    let streamID: String?
    let type: String
    let result: JSONValue?
    let error: CoreError?
}

struct CoreError: Codable, Error, LocalizedError {
    let code: String
    let message: String
    let details: JSONValue?
    var errorDescription: String? { message }

    init(code: String, message: String, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }
}

@MainActor
final class CoreClient {
    /// One protocol envelope must fit comfortably below macOS pipe pressure.
    /// The Go helper independently bounds all potentially large responses; this
    /// is the client-side guard against a malformed or runaway child process
    /// retaining an unbounded partial NDJSON line on the main actor.
    private static let maximumBufferedEnvelopeBytes = 8 * 1024 * 1024

    // The helper's read-only switch deliberately lives in its own process. A
    // view that creates a short-lived CoreClient must therefore inherit the
    // same policy as the main ClusterStore client before it can do anything
    // else. Keep the desired value in this app-wide actor-isolated state,
    // rather than trusting each feature view to remember a setup request.
    private static var applicationReadOnlyPolicy: Bool = {
        let config = AppRuntimeConfiguration.fromProcess()
        if let override = config.initialReadOnlyOverride { return override }
        return config.isDisposableOnly ? false : UserDefaults.standard.bool(forKey: "k9k.readOnly")
    }()
    private static var applicationPolicyGeneration: UInt64 = 0
    private static var applicationDisposableOnly = AppRuntimeConfiguration.fromProcess().isDisposableOnly
    // Explicit kubeconfig override and active context are synchronized across
    // primary, secondary, and relaunched helpers just like read-only policy, so
    // secondary sheets never read from a stale or default user context.
    private static var applicationKubeconfigPath: String?
    private static var applicationKubeconfigGeneration: UInt64 = 0
    private static var applicationSelectedContext: String?
    private static var applicationContextGeneration: UInt64 = 0

    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var diagnostics: FileHandle?
    private var buffer = Data()
    private var continuations: [String: CheckedContinuation<CoreEnvelope, Error>] = [:]
    // Reset with the transport: a relaunched helper starts writable and at its
    // process-startup kubeconfig/context state.
    private var appliedPolicyGeneration: UInt64?
    private var appliedKubeconfigGeneration: UInt64 = 0
    private var appliedContextGeneration: UInt64 = 0
    var onEvent: ((CoreEnvelope) -> Void)?

    /// Updates the desired policy synchronously on the main actor. Existing
    /// helpers replay it on their next request; fresh helpers replay it before
    /// their first normal request. This makes a Settings toggle global without
    /// requiring views with secondary clients to coordinate manually.
    static func setApplicationReadOnlyPolicy(_ enabled: Bool) {
        guard applicationReadOnlyPolicy != enabled else { return }
        applicationReadOnlyPolicy = enabled
        applicationPolicyGeneration &+= 1
    }

    static func setApplicationDisposableOnly(_ enabled: Bool) {
        applicationDisposableOnly = enabled
    }

    static func resetApplicationSessionStateForTesting(readOnly: Bool = false, disposableOnly: Bool = false) {
        applicationDisposableOnly = disposableOnly
        applicationReadOnlyPolicy = readOnly
        applicationPolicyGeneration &+= 1
        applicationKubeconfigPath = nil
        applicationKubeconfigGeneration = 0
        applicationSelectedContext = nil
        applicationContextGeneration = 0
    }

    static func setApplicationKubeconfigPath(_ path: String?) {
        let normalized = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (normalized?.isEmpty == false) ? normalized : nil
        guard applicationKubeconfigPath != target else { return }
        applicationKubeconfigPath = target
        applicationKubeconfigGeneration &+= 1
    }

    static func setApplicationSelectedContext(_ contextName: String?) {
        let normalized = contextName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (normalized?.isEmpty == false) ? normalized : nil
        guard applicationSelectedContext != target else { return }
        applicationSelectedContext = target
        applicationContextGeneration &+= 1
    }

    func start() throws {
        if let process, process.isRunning { return }
        // Process termination is delivered asynchronously. If a new request
        // arrives after a child has exited but before its handler reaches the
        // main actor, discard the stale pipe and launch a fresh helper.
        if process != nil {
            resetTransport()
            failOutstanding(CoreError(code: "helperExited", message: "The K9k Kubernetes helper stopped unexpectedly. Retry to relaunch it."))
        }
        guard let executable = helperURL() else { throw CoreError(code: "helperMissing", message: "K9k’s bundled helper is missing. Run `mise run build` to bundle k9k-core.") }
        let newProcess = Process()
        newProcess.executableURL = executable
        newProcess.arguments = ["serve"]
        if Self.applicationDisposableOnly {
            var environment = ProcessInfo.processInfo.environment
            environment["K9K_DISPOSABLE_ONLY"] = "1"
            for blocked in [
                "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
                "http_proxy", "https_proxy", "all_proxy",
                "KUBERNETES_MASTER", "KUBERNETES_SERVICE_HOST", "KUBERNETES_SERVICE_PORT",
                "K9S_CONFIG_DIR",
            ] {
                environment.removeValue(forKey: blocked)
            }
            for key in Array(environment.keys) where key.lowercased().hasPrefix("kubectl_") {
                environment.removeValue(forKey: key)
            }
            // An inherited XDG_CONFIG_HOME inside the real account home would
            // make the helper read and rewrite personal ~/.config/k9s files.
            // Isolated roots (e.g. HOME=$iso XDG_CONFIG_HOME=$iso/.config) pass.
            if let xdgConfigHome = environment["XDG_CONFIG_HOME"],
               !AppRuntimeConfiguration.isDisposableConfigHomePermitted(xdgConfigHome) {
                environment.removeValue(forKey: "XDG_CONFIG_HOME")
            }
            if let envKubeconfig = environment["KUBECONFIG"], !envKubeconfig.isEmpty {
                let disposableBoundary = AppRuntimeConfiguration.disposable()
                if !disposableBoundary.isPathPermitted(envKubeconfig) {
                    environment.removeValue(forKey: "KUBECONFIG")
                }
            }
            newProcess.environment = environment
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        newProcess.standardInput = stdin
        newProcess.standardOutput = stdout
        newProcess.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak newProcess] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let newProcess else { return }
            Task { @MainActor in self?.receive(data, from: newProcess) }
        }
        // The helper keeps stderr out of the protocol by design, but client-go
        // and auth providers may still write diagnostics there. Always drain
        // it so a noisy child can never block on a full pipe and appear to
        // hang the native app. User-facing failures remain structured stdout
        // protocol errors, never arbitrary stderr text.
        stderr.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        newProcess.terminationHandler = { [weak self, weak newProcess] _ in
            guard let newProcess else { return }
            Task { @MainActor in
                self?.helperDidExit(newProcess)
            }
        }
        try newProcess.run()
        process = newProcess
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        diagnostics = stderr.fileHandleForReading
    }

    func stop() {
        let current = process
        resetTransport()
        if current?.isRunning == true { current?.terminate() }
        failOutstanding(CoreError(code: "helperStopped", message: "The K9k Kubernetes helper was stopped."))
    }

    func request(_ operation: String, parameters: JSONValue = .object([:])) async throws -> CoreEnvelope {
        try start()
        if operation == "policy.readOnly" {
            if let enabled = parameters.objectValue?["enabled"]?.boolValue {
                Self.setApplicationReadOnlyPolicy(enabled)
            }
            let response = try await sendRequest(operation, parameters: parameters)
            if let enabled = parameters.objectValue?["enabled"]?.boolValue,
               enabled == Self.applicationReadOnlyPolicy {
                appliedPolicyGeneration = Self.applicationPolicyGeneration
            }
            return response
        }
        try await synchronizeApplicationReadOnlyPolicy()
        if operation == "kubeconfig.reload" {
            let response = try await sendRequest(operation, parameters: parameters)
            if let path = parameters.objectValue?["path"]?.stringValue, !path.isEmpty {
                Self.setApplicationKubeconfigPath(path)
            } else if parameters.objectValue?["useDefault"]?.boolValue == true {
                Self.setApplicationKubeconfigPath(nil)
            }
            appliedKubeconfigGeneration = Self.applicationKubeconfigGeneration
            appliedContextGeneration = 0
            return response
        }
        try await synchronizeApplicationKubeconfig()
        if operation == "context.select" {
            let response = try await sendRequest(operation, parameters: parameters)
            if let name = parameters.objectValue?["name"]?.stringValue, !name.isEmpty {
                Self.setApplicationSelectedContext(name)
                appliedContextGeneration = Self.applicationContextGeneration
            }
            return response
        }
        if !Self.contextIndependentOperations.contains(operation) {
            try await synchronizeApplicationSelectedContext()
        }
        return try await sendRequest(operation, parameters: parameters)
    }

    private static let contextIndependentOperations: Set<String> = [
        "health", "health.ping", "ping",
        "kubeconfig.status", "kubeconfig.reload",
        "context.list", "context.inspect",
        "config.summary", "config.document", "config.write",
        "helm.repository.inspect", "stream.cancel",
    ]

    /// Explicit synchronization is useful after the Settings toggle changes,
    /// while `request` still calls this automatically for every non-policy
    /// operation. The latter is the safety boundary for secondary sheets and
    /// helper relaunches.
    func synchronizeApplicationReadOnlyPolicy() async throws {
        try start()
        while appliedPolicyGeneration != Self.applicationPolicyGeneration {
            let generation = Self.applicationPolicyGeneration
            let enabled = Self.applicationReadOnlyPolicy
            _ = try await sendRequest("policy.readOnly", parameters: .object(["enabled": .bool(enabled)]))
            // A Settings change can occur while the helper responds. Replay
            // the newer value before allowing an ordinary operation through.
            if generation == Self.applicationPolicyGeneration {
                appliedPolicyGeneration = generation
            }
        }
    }

    private func synchronizeApplicationKubeconfig() async throws {
        while appliedKubeconfigGeneration != Self.applicationKubeconfigGeneration {
            let generation = Self.applicationKubeconfigGeneration
            let path = Self.applicationKubeconfigPath
            let params: JSONValue = if let path {
                .object(["path": .string(path)])
            } else {
                .object(["useDefault": .bool(true)])
            }
            _ = try await sendRequest("kubeconfig.reload", parameters: params)
            if generation == Self.applicationKubeconfigGeneration {
                appliedKubeconfigGeneration = generation
                // Reloading kubeconfig resets the helper's active context to
                // the file's current-context; force context replay if needed.
                appliedContextGeneration = 0
            }
        }
    }

    private func synchronizeApplicationSelectedContext() async throws {
        while appliedContextGeneration != Self.applicationContextGeneration {
            let generation = Self.applicationContextGeneration
            guard let contextName = Self.applicationSelectedContext else {
                appliedContextGeneration = generation
                return
            }
            _ = try await sendRequest("context.select", parameters: .object(["name": .string(contextName)]))
            if generation == Self.applicationContextGeneration {
                appliedContextGeneration = generation
            }
        }
    }

    private func sendRequest(_ operation: String, parameters: JSONValue) async throws -> CoreEnvelope {
        let id = UUID().uuidString
        let request = CoreRequest(version: 1, id: id, operation: operation, streamID: nil, params: parameters)
        let data = try JSONEncoder().encode(request) + Data([0x0A])
        guard let input else { throw CoreError(code: "transport", message: "K9k could not write to its helper.") }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation may have occurred while this request was
                // queued for the main actor. Do not leave a continuation that
                // only a future helper response could clear.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                continuations[id] = continuation
                do {
                    try input.write(contentsOf: data)
                } catch {
                    continuations.removeValue(forKey: id)
                    continuation.resume(throwing: CoreError(code: "transport", message: "K9k could not write to its helper."))
                    handleBrokenTransport()
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancelPendingRequest(id) }
        })
    }

    func cancel(streamID: String) async { _ = try? await request("stream.cancel", parameters: .object(["streamID": .string(streamID)])) }

    private func receive(_ data: Data, from sourceProcess: Process) {
        // A buffered read from an exited helper can arrive after a successful
        // relaunch. Never let an old child's NDJSON corrupt the new session.
        guard process === sourceProcess else { return }
        buffer.append(data)
        guard buffer.count <= Self.maximumBufferedEnvelopeBytes else {
            handleProtocolViolation("The K9k Kubernetes helper sent an oversized or incomplete protocol message.")
            return
        }
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.prefix(upTo: newline)
            buffer.removeSubrange(...newline)
            guard let envelope = try? JSONDecoder.k9k.decode(CoreEnvelope.self, from: line) else { continue }
            if envelope.type == "response", let id = envelope.id, let continuation = continuations.removeValue(forKey: id) {
                if let error = envelope.error { continuation.resume(throwing: error) } else { continuation.resume(returning: envelope) }
            } else { onEvent?(envelope) }
        }
    }

    private func failOutstanding(_ error: Error) {
        let pending = continuations
        continuations.removeAll()
        pending.values.forEach { $0.resume(throwing: error) }
    }

    private func cancelPendingRequest(_ id: String) {
        continuations.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func helperDidExit(_ exitedProcess: Process) {
        // An old termination handler must never tear down a newer helper that
        // was relaunched after a transient crash.
        guard process === exitedProcess else { return }
        resetTransport()
        failOutstanding(CoreError(code: "helperExited", message: "The K9k Kubernetes helper stopped unexpectedly. Retry to relaunch it."))
    }

    private func handleBrokenTransport() {
        let current = process
        resetTransport()
        if current?.isRunning == true { current?.terminate() }
        failOutstanding(CoreError(code: "transport", message: "K9k lost its connection to the Kubernetes helper. Retry to relaunch it."))
    }

    private func handleProtocolViolation(_ message: String) {
        let current = process
        resetTransport()
        if current?.isRunning == true { current?.terminate() }
        failOutstanding(CoreError(code: "protocol", message: message))
    }

    private func resetTransport() {
        input?.closeFile()
        input = nil
        output?.readabilityHandler = nil
        output?.closeFile()
        output = nil
        diagnostics?.readabilityHandler = nil
        diagnostics?.closeFile()
        diagnostics = nil
        process = nil
        buffer.removeAll(keepingCapacity: false)
        appliedPolicyGeneration = nil
        appliedKubeconfigGeneration = 0
        appliedContextGeneration = 0
    }

    private func helperURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["K9K_CORE_PATH"] { return URL(fileURLWithPath: override) }
        return Bundle.main.resourceURL?.appending(path: "k9k-core")
    }
}

private struct CoreRequest: Codable {
    let version: Int
    let id: String
    let operation: String
    let streamID: String?
    let params: JSONValue
}

extension JSONDecoder {
    static let k9k: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
