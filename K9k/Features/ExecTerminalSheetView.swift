import Foundation
import SwiftUI

/// Shared session-scoped interactive terminal sheet used by both Pod
/// exec/attach and Node Shell. Each instance owns a unique `sessionID` so
/// multiple cluster windows never hijack or terminate each other's streams.
struct ExecTerminalSheetView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let title: String
    let subtitle: String
    let footerNote: String
    let startButtonTitle: String
    let access: AccessReview?
    let missingNamespace: Bool
    var containers: [String] = []
    @Binding var selectedContainer: String
    var showsShellControls = false
    @Binding var preferredShell: String
    var shellAccessibilityLabel = "Shell program to execute"
    var confirmInterrupt = false
    var interruptWarning = "Sending Interrupt (Ctrl+C / SIGINT) goes directly to the attached container's main process and may stop it."
    var confirmStartTitle: String? = nil
    var confirmStartMessage: (() -> String)? = nil
    let onStart: (_ sessionID: UUID, _ shellProgram: String?) async -> Void

    @State private var sessionID = UUID()
    @State private var isStarting = false
    @State private var confirmCloseLive = false
    @State private var confirmInterruptDialog = false
    @State private var confirmStartDialog = false

    private var isConnected: Bool {
        store.streamID(forExecSession: sessionID) != nil
    }

    private var sessionDiagnostic: String? {
        store.diagnostic(forExecSession: sessionID)
    }

    private var validatedShell: String? {
        ExecShellValidator.validatedProgram(preferredShell)
    }

    private var startDisabled: Bool {
        isStarting
            || store.isReadOnly
            || missingNamespace
            || access?.allowed == false
            || (showsShellControls && validatedShell == nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                Label(
                    isConnected ? "Connected" : "Disconnected",
                    systemImage: isConnected ? "checkmark.circle.fill" : "circle.dashed"
                )
                .font(.caption)
                .foregroundStyle(isConnected ? Color.green : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                Button("Close") {
                    if isConnected {
                        confirmCloseLive = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            if store.isReadOnly {
                banner(icon: "lock.fill", color: .orange, text: "Read-only Mode blocks starting interactive terminal sessions.")
            } else if missingNamespace {
                banner(icon: "exclamationmark.triangle.fill", color: .orange, text: "A namespaced Pod is required for this terminal session.")
            } else if let access, !access.allowed {
                banner(
                    icon: "xmark.shield.fill",
                    color: .orange,
                    text: SensitiveMetadataRedactor.redactText(access.reason ?? "The active Kubernetes identity is not authorized to open this terminal session.")
                )
            }

            if let sessionDiagnostic, !sessionDiagnostic.isEmpty {
                banner(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    text: SensitiveMetadataRedactor.redactText(sessionDiagnostic)
                )
            }

            KubernetesTerminalView(
                bindOutput: { sink in store.setTerminalOutputSink(for: sessionID, sink) },
                sendInput: { data in Task { await store.sendExecInput(data, sessionID: sessionID) } },
                resize: { columns, rows in Task { await store.resizeExec(columns: columns, rows: rows, sessionID: sessionID) } }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            Divider()
            HStack(spacing: 10) {
                Text(footerNote)
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                Spacer()
                if containers.count > 1 && !isConnected {
                    Picker("Container", selection: $selectedContainer) {
                        ForEach(containers, id: \.self) { Text($0).tag($0) }
                    }
                    .frame(maxWidth: 180)
                }
                if showsShellControls && !isConnected {
                    TextField("Shell program", text: $preferredShell)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                        .accessibilityLabel(shellAccessibilityLabel)
                    Menu {
                        Button("POSIX sh (/bin/sh)") { preferredShell = "/bin/sh" }
                        Button("Bash (/bin/bash)") { preferredShell = "/bin/bash" }
                        Button("Almquist shell (/bin/ash)") { preferredShell = "/bin/ash" }
                        Button("Shell from PATH (sh)") { preferredShell = "sh" }
                    } label: {
                        Label("Shell Presets", systemImage: "chevron.down.circle")
                    }
                    .accessibilityLabel("Choose a common shell program")
                }
                if !isConnected {
                    if isStarting {
                        ProgressView().controlSize(.small)
                    }
                    Button(startButtonTitle) {
                        if confirmStartTitle != nil {
                            confirmStartDialog = true
                        } else {
                            start()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(startDisabled)
                } else {
                    Button("Interrupt") {
                        if confirmInterrupt {
                            confirmInterruptDialog = true
                        } else {
                            Task { await store.sendExecInput(Data([3]), sessionID: sessionID) }
                        }
                    }
                    Button("Disconnect", role: .destructive) {
                        Task { await store.closeExec(sessionID: sessionID) }
                    }
                }
            }
            .padding()
        }
        .frame(minWidth: 820, minHeight: 540)
        .interactiveDismissDisabled(isConnected)
        .confirmationDialog("Disconnect and close terminal?", isPresented: $confirmCloseLive, titleVisibility: .visible) {
            Button("Disconnect & Close", role: .destructive) {
                Task {
                    await store.closeExec(sessionID: sessionID)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Closing this sheet terminates the active terminal session.")
        }
        .confirmationDialog("Send SIGINT (Ctrl+C)?", isPresented: $confirmInterruptDialog, titleVisibility: .visible) {
            Button("Send Interrupt", role: .destructive) {
                Task { await store.sendExecInput(Data([3]), sessionID: sessionID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(interruptWarning)
        }
        .confirmationDialog(confirmStartTitle ?? "Start terminal session?", isPresented: $confirmStartDialog, titleVisibility: .visible) {
            Button(startButtonTitle, role: .destructive) { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmStartMessage?() ?? "K9k will start an interactive Kubernetes exec session.")
        }
        .onDisappear {
            store.clearTerminalOutputSink(for: sessionID)
            let id = sessionID
            Task { await store.closeExec(sessionID: id) }
        }
    }

    private func banner(icon: String, color: Color, text: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(color == .red ? .red : .primary)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(color.opacity(0.08))
            Divider()
        }
    }

    private func start() {
        let shell = showsShellControls ? validatedShell : nil
        guard !startDisabled else { return }
        isStarting = true
        Task {
            await onStart(sessionID, shell)
            isStarting = false
        }
    }
}
