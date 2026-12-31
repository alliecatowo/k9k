import AppKit
import Darwin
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

/// Process-wide reaper that terminates any live `k9k-core` helper processes on
/// application quit even if a sheet or secondary controller is still mounted.
private final class CoreProcessReaper: @unchecked Sendable {
    static let shared = CoreProcessReaper()

    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]
    private var installedObserver = false

    private init() {}

    func register(_ process: Process) {
        lock.lock()
        processes[ObjectIdentifier(process)] = process
        let shouldInstall = !installedObserver
        if shouldInstall { installedObserver = true }
        lock.unlock()

        if shouldInstall {
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { _ in
                CoreProcessReaper.shared.terminateAll()
            }
        }
    }

    func unregister(_ process: Process) {
        lock.lock()
        processes.removeValue(forKey: ObjectIdentifier(process))
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let active = Array(processes.values)
        processes.removeAll()
        lock.unlock()

        for process in active where process.isRunning {
            process.terminate()
        }
    }
}

/// Thread-safe handle container so `CoreClient.deinit` can detach pipe handlers
/// and terminate a running helper cleanly under Swift 6 strict concurrency.
private final class CoreTransportBox: @unchecked Sendable {
    private let lock = NSLock()
    var process: Process?
    var input: FileHandle?
    var output: FileHandle?
    var diagnostics: FileHandle?

    func set(process: Process, input: FileHandle, output: FileHandle, diagnostics: FileHandle) {
        lock.lock()
        self.process = process
        self.input = input
        self.output = output
        self.diagnostics = diagnostics
        lock.unlock()
    }

    func teardown(terminate: Bool) {
        lock.lock()
        let currentProcess = process
        let currentInput = input
        let currentOutput = output
        let currentDiagnostics = diagnostics
        process = nil
        input = nil
        output = nil
        diagnostics = nil
        lock.unlock()

        currentOutput?.readabilityHandler = nil
        currentDiagnostics?.readabilityHandler = nil
        try? currentInput?.close()
        try? currentOutput?.close()
        try? currentDiagnostics?.close()
        if let currentProcess {
            CoreProcessReaper.shared.unregister(currentProcess)
            if terminate && currentProcess.isRunning {
                currentProcess.terminate()
            }
        }
    }
}

@MainActor
final class CoreClient {
    /// One protocol envelope must fit within Go's `maxRequestBytes` (16 MiB).
    private static let maximumBufferedEnvelopeBytes = 16 * 1024 * 1024
    private nonisolated static let pipeReadChunkBytes = 65_536

    private static let ignoreSIGPIPE: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    private static let processConfiguration = AppRuntimeConfiguration.fromProcess()

    // The helper's read-only switch deliberately lives in its own process. A
    // view that creates a short-lived CoreClient must therefore inherit the
    // same policy as the main ClusterStore client before it can do anything
    // else.
    private static var applicationReadOnlyPolicy: Bool = {
        if let override = processConfiguration.initialReadOnlyOverride { return override }
        return processConfiguration.isDisposableOnly ? false : UserDefaults.standard.bool(forKey: "k9k.readOnly")
    }()
    private static var applicationPolicyGeneration: UInt64 = 0
    private static var applicationDisposableOnly = processConfiguration.isDisposableOnly
    private static var applicationKubeconfigPath: String?
    private static var applicationKubeconfigGeneration: UInt64 = 0
    private static var applicationSelectedContext: String?
    private static var applicationContextGeneration: UInt64 = 0

    private let transport = CoreTransportBox()
    private let writeQueue = DispatchQueue(label: "com.k9k.coreclient.write")
    private var readStreamContinuation: AsyncStream<(Process, Data)>.Continuation?
    private var readConsumerTask: Task<Void, Never>?
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var diagnostics: FileHandle?
    private var buffer = Data()
    private var continuations: [String: CheckedContinuation<CoreEnvelope, Error>] = [:]
    private var appliedPolicyGeneration: UInt64?
    private var appliedKubeconfigGeneration: UInt64 = 0
    private var appliedContextGeneration: UInt64 = 0
    var onEvent: ((CoreEnvelope) -> Void)?

    deinit {
        transport.teardown(terminate: true)
    }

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

    static func setApplicationKubeconfigPath(_ path: String?, forceReload: Bool = false) {
        let normalized = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (normalized?.isEmpty == false) ? normalized : nil
        guard forceReload || applicationKubeconfigPath != target else { return }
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
        _ = Self.ignoreSIGPIPE
        if let process, process.isRunning { return }
        if process != nil {
            resetTransport(terminate: false)
            failOutstanding(CoreError(code: "helperExited", message: "The K9k Kubernetes helper stopped unexpectedly. Retry to relaunch it."))
        }
        guard let executable = helperURL() else {
            throw CoreError(code: "helperMissing", message: "K9k’s bundled helper is missing. Run `mise run build` to bundle k9k-core.")
        }
        let newProcess = Process()
        newProcess.executableURL = executable
        newProcess.arguments = ["serve"]
        if Self.applicationDisposableOnly {
            newProcess.environment = Self.disposableEnvironment(from: ProcessInfo.processInfo.environment)
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        // Never allow a broken helper pipe to terminate the macOS GUI via SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        newProcess.standardInput = stdin
        newProcess.standardOutput = stdout
        newProcess.standardError = stderr
        let (readStream, readContinuation) = AsyncStream<(Process, Data)>.makeStream()
        readStreamContinuation = readContinuation
        readConsumerTask = Task { @MainActor [weak self] in
            for await (sourceProcess, data) in readStream {
                self?.receive(data, from: sourceProcess)
            }
        }
        let readFD = stdout.fileHandleForReading.fileDescriptor
        stdout.fileHandleForReading.readabilityHandler = { [weak newProcess] handle in
            let data = Self.readPipeChunk(fd: readFD)
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                readContinuation.finish()
                return
            }
            guard let newProcess else { return }
            readContinuation.yield((newProcess, data))
        }
        let stderrFD = stderr.fileHandleForReading.fileDescriptor
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = Self.readPipeChunk(fd: stderrFD)
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }
        newProcess.terminationHandler = { [weak self, weak newProcess] _ in
            readContinuation.finish()
            guard let newProcess else { return }
            Task { @MainActor in
                self?.helperDidExit(newProcess)
            }
        }
        try newProcess.run()
        CoreProcessReaper.shared.register(newProcess)
        process = newProcess
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        diagnostics = stderr.fileHandleForReading
        transport.set(
            process: newProcess,
            input: stdin.fileHandleForWriting,
            output: stdout.fileHandleForReading,
            diagnostics: stderr.fileHandleForReading
        )
    }

    /// Performs a single POSIX `read(2)` on a readable pipe fd so it returns
    /// available bytes immediately without blocking for `pipeReadChunkBytes`
    /// and without raising Objective-C exceptions on closed descriptors.
    private nonisolated static func readPipeChunk(fd: Int32) -> Data {
        var buffer = [UInt8](repeating: 0, count: pipeReadChunkBytes)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                return Data(buffer.prefix(count))
            }
            if count == 0 {
                return Data()
            }
            if errno == EINTR {
                continue
            }
            return Data()
        }
    }

    private static func disposableEnvironment(from source: [String: String]) -> [String: String] {
        var environment: [String: String] = ["K9K_DISPOSABLE_ONLY": "1"]
        var allowlist: [String] = ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"]
        #if K9K_ALLOW_HELPER_OVERRIDE
        allowlist.append(contentsOf: ["K9K_POLICY_TEST_LOG", "K9K_ENV_AUDIT_LOG", "K9K_PF_DIR", "K9K_TEST_HELPER_DIR"])
        #endif
        for key in allowlist {
            if let value = source[key] {
                environment[key] = value
            }
        }
        if let xdgConfigHome = source["XDG_CONFIG_HOME"],
           AppRuntimeConfiguration.isDisposableConfigHomePermitted(xdgConfigHome) {
            environment["XDG_CONFIG_HOME"] = xdgConfigHome
        }
        if let envKubeconfig = source["KUBECONFIG"], !envKubeconfig.isEmpty,
           AppRuntimeConfiguration.disposable().isPathPermitted(envKubeconfig) {
            environment["KUBECONFIG"] = envKubeconfig
        }
        return environment
    }

    func stop() {
        resetTransport(terminate: true)
        failOutstanding(CoreError(code: "helperStopped", message: "The K9k Kubernetes helper was stopped."))
    }

    func request(_ operation: String, parameters: JSONValue = .object([:])) async throws -> CoreEnvelope {
        try start()
        if operation == "policy.readOnly" {
            if let enabled = parameters.objectValue?["enabled"]?.boolValue {
                Self.setApplicationReadOnlyPolicy(enabled)
            }
            let generation = Self.applicationPolicyGeneration
            let response = try await sendRequest(operation, parameters: parameters)
            if let enabled = parameters.objectValue?["enabled"]?.boolValue,
               enabled == Self.applicationReadOnlyPolicy,
               generation == Self.applicationPolicyGeneration {
                appliedPolicyGeneration = generation
            }
            return response
        }

        let needsContext = !Self.contextIndependentOperations.contains(operation)
        if operation == "kubeconfig.reload" {
            try await synchronizePolicyOnly()
            let response = try await sendRequest(operation, parameters: parameters)
            let previousGen = Self.applicationKubeconfigGeneration
            if let path = parameters.objectValue?["path"]?.stringValue, !path.isEmpty {
                Self.setApplicationKubeconfigPath(path, forceReload: true)
            } else if parameters.objectValue?["useDefault"]?.boolValue == true {
                Self.setApplicationKubeconfigPath(nil, forceReload: true)
            } else {
                Self.setApplicationKubeconfigPath(Self.applicationKubeconfigPath, forceReload: true)
            }
            if Self.applicationKubeconfigGeneration == previousGen &+ 1 {
                appliedKubeconfigGeneration = Self.applicationKubeconfigGeneration
            }
            appliedContextGeneration = 0
            return response
        }

        if operation == "context.select" {
            try await synchronizeSessionState(needsContext: false)
            let previousContextGen = Self.applicationContextGeneration
            let response = try await sendRequest(operation, parameters: parameters)
            if let name = parameters.objectValue?["name"]?.stringValue, !name.isEmpty {
                Self.setApplicationSelectedContext(name)
                if Self.applicationContextGeneration == previousContextGen
                    || Self.applicationContextGeneration == previousContextGen &+ 1 {
                    appliedContextGeneration = Self.applicationContextGeneration
                }
            }
            return response
        }

        try await synchronizeSessionState(needsContext: needsContext)
        return try await sendRequest(operation, parameters: parameters)
    }

    private static let contextIndependentOperations: Set<String> = [
        "health", "health.ping", "ping",
        "kubeconfig.status", "kubeconfig.reload",
        "context.list", "context.inspect",
        "context.update", "context.rename", "context.copy", "context.delete",
        "config.summary", "config.document", "config.write",
        "exec.stdin", "exec.stdin.close", "exec.resize",
        "helm.repository.inspect", "stream.cancel",
    ]

    /// Replays policy, kubeconfig, and (when required) selected context until
    /// all applicable generations match simultaneously so a read-only toggle
    /// made during a kubeconfig/context await can never slip through.
    private func synchronizeSessionState(needsContext: Bool) async throws {
        try start()
        while appliedPolicyGeneration != Self.applicationPolicyGeneration
            || appliedKubeconfigGeneration != Self.applicationKubeconfigGeneration
            || (needsContext && appliedContextGeneration != Self.applicationContextGeneration) {
            if appliedPolicyGeneration != Self.applicationPolicyGeneration {
                try await synchronizePolicyOnly()
                continue
            }
            if appliedKubeconfigGeneration != Self.applicationKubeconfigGeneration {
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
                    appliedContextGeneration = 0
                }
                continue
            }
            if needsContext && appliedContextGeneration != Self.applicationContextGeneration {
                let generation = Self.applicationContextGeneration
                guard let contextName = Self.applicationSelectedContext else {
                    appliedContextGeneration = generation
                    continue
                }
                _ = try await sendRequest("context.select", parameters: .object(["name": .string(contextName)]))
                if generation == Self.applicationContextGeneration {
                    appliedContextGeneration = generation
                }
            }
        }
    }

    private func synchronizePolicyOnly() async throws {
        try start()
        while appliedPolicyGeneration != Self.applicationPolicyGeneration {
            let generation = Self.applicationPolicyGeneration
            let enabled = Self.applicationReadOnlyPolicy
            _ = try await sendRequest("policy.readOnly", parameters: .object(["enabled": .bool(enabled)]))
            if generation == Self.applicationPolicyGeneration {
                appliedPolicyGeneration = generation
            }
        }
    }

    /// Explicit synchronization helper preserved for callers needing a barrier.
    func synchronizeApplicationReadOnlyPolicy() async throws {
        try await synchronizePolicyOnly()
    }

    private func sendRequest(_ operation: String, parameters: JSONValue) async throws -> CoreEnvelope {
        let id = UUID().uuidString
        let request = CoreRequest(version: 1, id: id, operation: operation, streamID: nil, params: parameters)
        let data = try JSONEncoder().encode(request) + Data([0x0A])
        guard let handle = input, let targetProcess = process else {
            throw CoreError(code: "transport", message: "K9k could not write to its helper.")
        }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                continuations[id] = continuation
                writeQueue.async { [weak self, weak targetProcess] in
                    do {
                        try handle.write(contentsOf: data)
                    } catch {
                        Task { @MainActor [weak self, weak targetProcess] in
                            guard let self, let targetProcess, self.process === targetProcess else { return }
                            self.continuations.removeValue(forKey: id)?
                                .resume(throwing: CoreError(code: "transport", message: "K9k could not write to its helper."))
                            self.handleBrokenTransport()
                        }
                    }
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancelPendingRequest(id) }
        })
    }

    func cancel(streamID: String) async {
        // Never relaunch a stopped/dead helper solely to cancel a defunct stream.
        guard let process, process.isRunning else { return }
        _ = try? await sendRequest("stream.cancel", parameters: .object(["streamID": .string(streamID)]))
    }

    private func receive(_ data: Data, from sourceProcess: Process) {
        guard process === sourceProcess else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.prefix(upTo: newline)
            buffer.removeSubrange(...newline)
            guard line.count <= Self.maximumBufferedEnvelopeBytes else {
                handleProtocolViolation("The K9k Kubernetes helper sent an oversized protocol message.")
                return
            }
            guard !line.isEmpty else { continue }
            guard let envelope = try? JSONDecoder.k9k.decode(CoreEnvelope.self, from: line) else {
                handleProtocolViolation("The K9k Kubernetes helper sent an unreadable protocol message.")
                return
            }
            if envelope.type == "response", let id = envelope.id, let continuation = continuations.removeValue(forKey: id) {
                if let error = envelope.error { continuation.resume(throwing: error) } else { continuation.resume(returning: envelope) }
            } else {
                onEvent?(envelope)
            }
        }
        guard buffer.count <= Self.maximumBufferedEnvelopeBytes else {
            handleProtocolViolation("The K9k Kubernetes helper sent an oversized or incomplete protocol message.")
            return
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
        guard process === exitedProcess else { return }
        resetTransport(terminate: false)
        failOutstanding(CoreError(code: "helperExited", message: "The K9k Kubernetes helper stopped unexpectedly. Retry to relaunch it."))
    }

    private func handleBrokenTransport() {
        resetTransport(terminate: true)
        failOutstanding(CoreError(code: "transport", message: "K9k lost its connection to the Kubernetes helper. Retry to relaunch it."))
    }

    private func handleProtocolViolation(_ message: String) {
        resetTransport(terminate: true)
        failOutstanding(CoreError(code: "protocol", message: message))
    }

    private func resetTransport(terminate: Bool) {
        readStreamContinuation?.finish()
        readStreamContinuation = nil
        readConsumerTask?.cancel()
        readConsumerTask = nil
        transport.teardown(terminate: terminate)
        input = nil
        output = nil
        diagnostics = nil
        process = nil
        buffer.removeAll(keepingCapacity: false)
        appliedPolicyGeneration = nil
        appliedKubeconfigGeneration = 0
        appliedContextGeneration = 0
    }

    private func helperURL() -> URL? {
        #if DEBUG || K9K_ALLOW_HELPER_OVERRIDE
        if let rawOverride = ProcessInfo.processInfo.environment["K9K_CORE_PATH"] {
            let trimmed = rawOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return nil }
            let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath()
            return Self.isExecutableRegularFile(atPath: resolved.path) ? resolved : nil
        }
        #endif
        guard let bundled = Bundle.main.resourceURL?.appending(path: "k9k-core") else { return nil }
        return Self.isExecutableRegularFile(atPath: bundled.path) ? bundled : nil
    }

    private static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return fm.isExecutableFile(atPath: path)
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
