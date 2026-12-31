import Foundation
import Observation
import SwiftUI

struct K9sPluginValidationError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Validated, direct-exec launch plan for a K9s plugin.
///
/// Plugins execute directly via `Process(executableURL:arguments:)` — never
/// through `/bin/zsh -lc <concatenated string>`. Resource metadata and target
/// cluster context are injected via environment variables (`NAME`, `NAMESPACE`,
/// `RESOURCE_NAME`, `CONTEXT`, `CLUSTER`, `KUBECONFIG`) so shell interpreters
/// like `sh -c` never suffer double-interpretation shell injection.
struct K9sPluginExecutionPlan: Equatable {
    let executableURL: URL
    let arguments: [String]
    let environment: [String: String]
    let displayCommand: String
    let targetSummary: String

    private static let shellNames: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]

    static func build(
        plugin: K9sPlugin,
        resource: ResourceSummary,
        type: ResourceType,
        context: KubeContext?,
        kubeconfigPath: String?,
        isReadOnly: Bool,
        isDisposableOnly: Bool,
        inputValues: [String: String] = [:],
        environment baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> Result<K9sPluginExecutionPlan, K9sPluginValidationError> {
        if isReadOnly {
            return .failure(K9sPluginValidationError(message: "Disable Read-only Mode before running K9s plugins."))
        }
        if isDisposableOnly {
            return .failure(K9sPluginValidationError(message: "K9s host plugins are disabled in Disposable-only Mode."))
        }
        guard let context else {
            return .failure(K9sPluginValidationError(message: "Connect to a Kubernetes context before running a K9s plugin."))
        }

        let fieldsToCheck: [String] = [
            resource.name,
            resource.namespace ?? "",
            type.resource,
            resource.kind,
            context.name,
            context.cluster,
            context.user,
            kubeconfigPath ?? "",
        ] + Array(inputValues.values)
        for field in fieldsToCheck where containsControlChars(field) {
            return .failure(K9sPluginValidationError(message: "Refusing to run plugin because a target field contains control characters."))
        }

        let trimmedCommand = plugin.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty, !containsControlChars(trimmedCommand) else {
            return .failure(K9sPluginValidationError(message: "Plugin command is empty or contains invalid control characters."))
        }
        guard let executableURL = resolveExecutable(trimmedCommand, path: baseEnvironment["PATH"] ?? "", fileManager: fileManager) else {
            return .failure(K9sPluginValidationError(message: "Could not find executable regular file “\(trimmedCommand)”."))
        }

        var env = baseEnvironment
        let namespace = resource.namespace ?? ""
        env["NAME"] = resource.name
        env["NAMESPACE"] = namespace
        env["RESOURCE_NAME"] = type.resource
        env["RESOURCE"] = type.resource
        env["RESOURCE_KIND"] = resource.kind
        env["CONTEXT"] = context.name
        env["CLUSTER"] = context.cluster
        env["USER"] = context.user
        if let kubeconfigPath, !kubeconfigPath.isEmpty {
            env["KUBECONFIG"] = kubeconfigPath
        }
        for (key, value) in inputValues where !key.isEmpty {
            env[key] = value
        }

        let isShell = shellNames.contains(executableURL.lastPathComponent.lowercased())
        let resolvedArgs: [String]
        if isShell {
            // Never interpolate untrusted resource fields into shell scripts.
            // Child shells read $NAME, $NAMESPACE, $RESOURCE_NAME, $CONTEXT, etc.
            // directly from the injected process environment.
            resolvedArgs = plugin.args
        } else {
            resolvedArgs = plugin.args.map { expandPlaceholders($0, env: env) }
        }

        let displayParts = [executableURL.path] + resolvedArgs.map(shellDisplayQuote)
        let kubeconfigDisplay = kubeconfigPath.map { SensitiveMetadataRedactor.redactPath($0) } ?? "default kubeconfig"
        let summary = "Context: \(context.name) · Cluster: \(context.cluster) · \(kubeconfigDisplay)"

        return .success(K9sPluginExecutionPlan(
            executableURL: executableURL,
            arguments: resolvedArgs,
            environment: env,
            displayCommand: displayParts.joined(separator: " "),
            targetSummary: summary
        ))
    }

    private static func containsControlChars(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func resolveExecutable(_ command: String, path: String, fileManager: FileManager) -> URL? {
        func isExecutableRegularFile(_ candidate: String) -> Bool {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            return fileManager.isExecutableFile(atPath: candidate)
        }
        if command.contains("/") {
            return isExecutableRegularFile(command) ? URL(fileURLWithPath: command) : nil
        }
        guard !command.contains(where: \.isWhitespace) else { return nil }
        for directory in path.split(separator: ":", omittingEmptySubsequences: true) {
            let candidate = String(directory) + "/" + command
            if isExecutableRegularFile(candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    private static func expandPlaceholders(_ value: String, env: [String: String]) -> String {
        value.replacing(/\$(NAMESPACE|RESOURCE_NAME|RESOURCE|NAME|CONTEXT|CLUSTER)/) { match in
            env[String(match.output.1)] ?? ""
        }
    }

    private static func shellDisplayQuote(_ value: String) -> String {
        if !value.isEmpty && value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./:=@+".contains($0)) }) {
            return value
        }
        return "'" + value.replacing("'", with: "'\\''") + "'"
    }
}

private final class LockedPluginProcessState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var readHandle: FileHandle?
    private var terminatedByUser = false
    private var timedOut = false
    private var outputData = Data()
    private var truncated = false

    func attach(process: Process, readHandle: FileHandle) {
        lock.lock()
        self.process = process
        self.readHandle = readHandle
        self.terminatedByUser = false
        self.timedOut = false
        self.outputData = Data()
        self.truncated = false
        lock.unlock()
    }

    func appendOutput(_ chunk: Data, limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if outputData.count >= limit {
            truncated = true
            return false
        }
        let remaining = limit - outputData.count
        if chunk.count > remaining {
            outputData.append(chunk.prefix(remaining))
            truncated = true
        } else {
            outputData.append(chunk)
        }
        return true
    }

    func snapshotOutput() -> (text: String, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (SensitiveMetadataRedactor.redactText(String(decoding: outputData, as: UTF8.self)), truncated)
    }

    func markUserStop() -> Process? {
        lock.lock()
        terminatedByUser = true
        let active = process
        lock.unlock()
        return active
    }

    func markTimeout() -> Process? {
        lock.lock()
        timedOut = true
        let active = process
        lock.unlock()
        return active
    }

    func currentProcess() -> Process? {
        lock.lock()
        defer { lock.unlock() }
        return process
    }

    func finish() -> (userStopped: Bool, timedOut: Bool) {
        lock.lock()
        readHandle?.readabilityHandler = nil
        try? readHandle?.close()
        readHandle = nil
        process = nil
        let result = (terminatedByUser, timedOut)
        lock.unlock()
        return result
    }
}

@MainActor
@Observable
final class K9sPluginProcessController {
    var output = ""
    var isRunning = false
    var isTruncated = false
    var exitDescription: String?

    private let state = LockedPluginProcessState()
    private var timeoutTask: Task<Void, Never>?

    func run(plan: K9sPluginExecutionPlan) {
        guard !isRunning else { return }
        output = ""
        isTruncated = false
        exitDescription = nil
        isRunning = true

        let process = Process()
        let pipe = Pipe()
        process.executableURL = plan.executableURL
        process.arguments = plan.arguments
        process.environment = plan.environment
        process.standardOutput = pipe
        process.standardError = pipe

        let readHandle = pipe.fileHandleForReading
        state.attach(process: process, readHandle: readHandle)

        readHandle.readabilityHandler = { [weak self, state] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            _ = state.appendOutput(data, limit: FeatureLimits.maxPluginOutputBytes)
            let snapshot = state.snapshotOutput()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.output = snapshot.text
                self.isTruncated = snapshot.truncated
            }
        }

        timeoutTask?.cancel()
        timeoutTask = Task { [weak self, state] in
            do {
                try await Task.sleep(for: .seconds(FeatureLimits.pluginTimeoutSeconds))
            } catch {
                return
            }
            guard let active = state.markTimeout(), active.isRunning else { return }
            active.terminate()
            try? await Task.sleep(for: .seconds(2))
            if active.isRunning {
                kill(active.processIdentifier, SIGKILL)
            }
            _ = self
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self, state] in
            do {
                try process.run()
                process.waitUntilExit()
                readHandle.readabilityHandler = nil
                if let trailing = try? readHandle.readToEnd(), !trailing.isEmpty {
                    _ = state.appendOutput(trailing, limit: FeatureLimits.maxPluginOutputBytes)
                }
                let finalSnapshot = state.snapshotOutput()
                let flags = state.finish()
                let code = process.terminationStatus
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.timeoutTask?.cancel()
                    self.timeoutTask = nil
                    self.output = finalSnapshot.text
                    self.isTruncated = finalSnapshot.truncated
                    self.isRunning = false
                    if flags.timedOut {
                        self.exitDescription = "Timed out after \(Int(FeatureLimits.pluginTimeoutSeconds)) seconds."
                    } else if flags.userStopped {
                        self.exitDescription = "Stopped."
                    } else if code == 0 {
                        self.exitDescription = "Completed successfully."
                    } else {
                        self.exitDescription = "Exited with status \(code)."
                    }
                }
            } catch {
                _ = state.finish()
                let message = SensitiveMetadataRedactor.redactText(error.localizedDescription)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.timeoutTask?.cancel()
                    self.timeoutTask = nil
                    self.isRunning = false
                    self.exitDescription = "Could not start: \(message)"
                }
            }
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let active = state.markUserStop(), active.isRunning else { return }
        active.terminate()
        let pid = active.processIdentifier
        let state = self.state
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            if state.currentProcess()?.processIdentifier == pid, kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
        }
    }
}

/// K9s plugins are user-authored host commands. K9k never launches one on
/// discovery; this sheet blocks Read-only/Disposable-only modes, executes
/// directly without shell string interpolation, injects the active cluster
/// context and kubeconfig, and requires explicit confirmation.
struct K9sPluginRunnerView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let plugin: K9sPlugin
    let resource: ResourceSummary
    let type: ResourceType

    @State private var controller = K9sPluginProcessController()
    @State private var inputValues: [String: String] = [:]
    @State private var confirmRun = false

    private var planResult: Result<K9sPluginExecutionPlan, K9sPluginValidationError> {
        K9sPluginExecutionPlan.build(
            plugin: plugin,
            resource: resource,
            type: type,
            context: store.selectedContext,
            kubeconfigPath: store.explicitKubeconfigPath,
            isReadOnly: store.isReadOnly,
            isDisposableOnly: store.isDisposableOnly,
            inputValues: inputValues
        )
    }

    var body: some View {
        let result = planResult
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(plugin.name).font(.headline)
                    Text(plugin.description)
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(controller.isRunning)
            }
            .padding()
            Divider()
            Form {
                Section("Target") {
                    LabeledContent("Resource", value: "\(resource.kind) / \(resource.name)")
                    LabeledContent("Namespace", value: resource.namespace ?? "Cluster-scoped")
                    LabeledContent("Context", value: store.selectedContext?.name ?? "Disconnected")
                    if let kubeconfig = store.explicitKubeconfigPath, !kubeconfig.isEmpty {
                        LabeledContent("Kubeconfig", value: SensitiveMetadataRedactor.redactPath(kubeconfig))
                    }
                }
                if let inputs = plugin.inputs, !inputs.isEmpty {
                    Section("Inputs") {
                        ForEach(inputs, id: \.name) { input in
                            TextField(
                                input.label.isEmpty ? input.name : input.label,
                                text: Binding(
                                    get: { inputValues[input.name] ?? input.defaultValue ?? "" },
                                    set: { inputValues[input.name] = $0 }
                                )
                            )
                            .disabled(controller.isRunning)
                        }
                    }
                }
                Section("Command") {
                    switch result {
                    case .success(let plan):
                        Text(plan.displayCommand)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        Text(plan.targetSummary)
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        Text("Executed directly with NAME, NAMESPACE, RESOURCE_NAME, CONTEXT, CLUSTER, and KUBECONFIG in the environment. This is a user-configured host command.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    case .failure(let error):
                        Label(error.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if plugin.background {
                        Text("Note: K9s marks this plugin as background; K9k runs it foreground-bounded with a \(Int(FeatureLimits.pluginTimeoutSeconds))-second limit.")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(controller.output.isEmpty ? "Output will appear here." : controller.output)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if controller.isTruncated {
                        Text("Output truncated at \(FeatureLimits.maxPluginOutputBytes / 1024) KiB.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding()
            }
            .frame(minHeight: 210)
            Divider()
            HStack {
                if controller.isRunning {
                    ProgressView().controlSize(.small)
                }
                if let exitDescription = controller.exitDescription {
                    Text(exitDescription)
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                if controller.isRunning {
                    Button("Stop", role: .destructive) { controller.stop() }
                } else {
                    Button("Run Plugin…") { confirmRun = true }
                        .keyboardShortcut(.defaultAction)
                        .disabled({ if case .success = result { return false }; return true }())
                }
            }
            .padding()
        }
        .frame(minWidth: 760, minHeight: 560)
        .interactiveDismissDisabled(controller.isRunning)
        .onAppear {
            if let inputs = plugin.inputs {
                for input in inputs where inputValues[input.name] == nil {
                    inputValues[input.name] = input.defaultValue ?? ""
                }
            }
        }
        .confirmationDialog("Run K9s plugin?", isPresented: $confirmRun, titleVisibility: .visible) {
            Button("Run \(plugin.name)", role: plugin.dangerous ? .destructive : nil) {
                if case .success(let plan) = planResult {
                    controller.run(plan: plan)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if case .success(let plan) = planResult {
                Text("Target: \(plan.targetSummary)\n\nCommand:\n\(plan.displayCommand)")
            } else {
                Text("This plugin cannot run in the current mode.")
            }
        }
        .onDisappear { controller.stop() }
    }
}
