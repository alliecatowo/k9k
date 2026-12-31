import Darwin
import Foundation
import SwiftUI

/// A deliberately narrow bridge to the operator's existing macOS OpenSSH
/// setup. K9k neither stores credentials nor guesses a host: the user enters
/// an SSH config alias or a `user@host` target, and `/usr/bin/ssh` runs over a
/// real local PTY using the existing SSH agent and `~/.ssh/config`.
struct HostSSHTerminalView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var target = ""
    @State private var port = ""
    @State private var rememberTarget = false
    @State private var confirmConnect = false
    @StateObject private var session = HostSSHSession()

    private static let rememberedTargetKey = "hostSSH.target"
    private static let rememberedPortKey = "hostSSH.port"
    private static let rememberEnabledKey = "hostSSH.rememberEnabled"

    private var validationError: String? {
        HostSSHSession.validationMessage(target: target, port: port)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Host SSH").font(.headline)
                    Text(session.status)
                        .font(.caption)
                        .foregroundStyle(session.isConnected ? .green : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        .lineLimit(1)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(session.isRunning)
            }
            .padding()
            Divider()

            if store.isReadOnly {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("Read-only Mode does not restrict SSH commands on remote hosts. Only connect when intended.")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            KubernetesTerminalView(
                bindOutput: { sink in session.bindOutput(sink) },
                sendInput: { session.send($0) },
                resize: { cols, rows in session.resize(columns: cols, rows: rows) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            Divider()
            HStack(spacing: 10) {
                TextField("SSH host or config alias", text: $target, prompt: Text("prod-bastion or ops@prod.example"))
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 260)
                    .disabled(session.isRunning)
                    .accessibilityLabel("SSH host or config alias")
                TextField("Port", text: $port, prompt: Text("22"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 78)
                    .disabled(session.isRunning)
                    .accessibilityLabel("SSH port")
                Toggle("Remember", isOn: $rememberTarget)
                    .toggleStyle(.checkbox)
                    .disabled(session.isRunning || store.isDisposableOnly)
                    .help(store.isDisposableOnly ? "Disabled in Disposable-only Mode." : "Persist this target in local app preferences")
                if session.isRunning {
                    Button("Disconnect", role: .destructive) { session.stop() }
                } else {
                    Button("Connect…") { confirmConnect = true }
                        .disabled(validationError != nil)
                }
            }
            .padding(.horizontal)
            .padding(.top, 10)
            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
            }
            Text("K9k starts `/usr/bin/ssh -tt` over a local PTY with BatchMode enabled and `--` before the target. It uses your existing SSH config and agent, never stores credentials, and passes no Kubernetes or cloud environment variables.")
                .font(.caption)
                .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.bottom, 12)
        }
        .frame(minWidth: 820, minHeight: 540)
        .interactiveDismissDisabled(session.isRunning)
        .onAppear {
            if !store.isDisposableOnly, store.preferencesStore.bool(forKey: Self.rememberEnabledKey) {
                rememberTarget = true
                target = store.preferencesStore.string(forKey: Self.rememberedTargetKey) ?? ""
                port = store.preferencesStore.string(forKey: Self.rememberedPortKey) ?? ""
            }
        }
        .onChange(of: rememberTarget) { _, enabled in
            persistIfAllowed(enabled: enabled)
        }
        .confirmationDialog(
            "Connect via SSH?",
            isPresented: $confirmConnect,
            titleVisibility: .visible
        ) {
            Button("Connect") {
                persistIfAllowed(enabled: rememberTarget)
                session.start(target: target, port: port)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
            let portLabel = trimmedPort.isEmpty ? "default port" : "port \(trimmedPort)"
            Text("K9k will open `/usr/bin/ssh` to “\(target.trimmingCharacters(in: .whitespacesAndNewlines))” (\(portLabel)).")
        }
        .onDisappear { session.stop() }
    }

    private func persistIfAllowed(enabled: Bool) {
        guard store.canPersistPreferences, !store.isDisposableOnly else { return }
        let defaults = store.preferencesStore
        defaults.set(enabled, forKey: Self.rememberEnabledKey)
        if enabled {
            defaults.set(target.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.rememberedTargetKey)
            defaults.set(port.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.rememberedPortKey)
        } else {
            defaults.removeObject(forKey: Self.rememberedTargetKey)
            defaults.removeObject(forKey: Self.rememberedPortKey)
        }
    }
}

@MainActor
final class HostSSHSession: ObservableObject {
    @Published private(set) var status = "Disconnected"
    @Published private(set) var isRunning = false
    @Published private(set) var isConnected = false

    private var process: Process?
    private var masterHandle: FileHandle?
    private var masterFD: Int32 = -1
    private var output: ((Data) -> Void)?
    private var activeTarget = ""
    private var columns = 120
    private var rows = 36
    private let outputQueue = DispatchQueue(label: "k9k.hostssh.output")

    func bindOutput(_ sink: @escaping (Data) -> Void) {
        output = sink
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        self.columns = columns
        self.rows = rows
        guard masterFD >= 0 else { return }
        var ws = winsize(
            ws_row: UInt16(clamping: rows),
            ws_col: UInt16(clamping: columns),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        _ = ioctl(masterFD, TIOCSWINSZ, &ws)
    }

    func start(target: String, port: String) {
        if let validation = Self.validationMessage(target: target, port: port) {
            status = validation
            return
        }
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)

        var master: Int32 = -1
        var slave: Int32 = -1
        var ws = winsize(
            ws_row: UInt16(clamping: rows),
            ws_col: UInt16(clamping: columns),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            status = "Could not allocate local PTY for SSH."
            isConnected = false
            return
        }

        let masterHandle = FileHandle(fileDescriptor: master, closeOnDealloc: true)
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = ["-tt", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]
        if !trimmedPort.isEmpty {
            arguments += ["-p", trimmedPort]
        }
        arguments += ["--", trimmedTarget]
        process.arguments = arguments
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle
        process.environment = Self.minimalEnvironment()

        masterHandle.readabilityHandler = { [weak self, outputQueue] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            outputQueue.async { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    if !self.isConnected {
                        self.isConnected = true
                        self.status = "Session running · \(self.activeTarget)"
                    }
                    self.output?(data)
                }
            }
        }
        process.terminationHandler = { [weak self] completed in
            Task { @MainActor [weak self] in
                self?.finished(completed)
            }
        }

        do {
            try process.run()
            // Close the parent's copy of the slave PTY so EOF arrives when ssh exits.
            try? slaveHandle.close()
            self.process = process
            self.masterHandle = masterHandle
            self.masterFD = master
            self.activeTarget = trimmedTarget
            self.isRunning = true
            self.isConnected = false
            self.status = "Connecting to \(trimmedTarget)…"
        } catch {
            masterHandle.readabilityHandler = nil
            try? slaveHandle.close()
            try? masterHandle.close()
            status = "Could not start SSH: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
            isConnected = false
        }
    }

    func send(_ data: Data) {
        guard isRunning, let masterHandle else { return }
        do {
            try masterHandle.write(contentsOf: data)
        } catch {
            status = "SSH input failed: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
            stop()
        }
    }

    func stop() {
        let current = process
        process = nil
        masterHandle?.readabilityHandler = nil
        try? masterHandle?.close()
        masterHandle = nil
        masterFD = -1
        isRunning = false
        isConnected = false
        activeTarget = ""
        if current?.isRunning == true { current?.terminate() }
        if status != "Disconnected" { status = "Disconnected" }
    }

    private func finished(_ completed: Process) {
        guard process === completed else { return }
        process = nil
        masterHandle?.readabilityHandler = nil
        try? masterHandle?.close()
        masterHandle = nil
        masterFD = -1
        isRunning = false
        isConnected = false
        activeTarget = ""
        status = completed.terminationStatus == 0
            ? "SSH session ended."
            : "SSH exited with status \(completed.terminationStatus)."
    }

    static func validationMessage(target: String, port: String) -> String? {
        HostSSHValidator.validationMessage(target: target, port: port)
    }

    private static func minimalEnvironment() -> [String: String] {
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "TERM": "xterm-256color",
            "LANG": ProcessInfo.processInfo.environment["LANG"] ?? "en_US.UTF-8",
        ]
        if let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !agent.isEmpty {
            environment["SSH_AUTH_SOCK"] = agent
        }
        if let locale = ProcessInfo.processInfo.environment["LC_ALL"], !locale.isEmpty {
            environment["LC_ALL"] = locale
        }
        return environment
    }
}
