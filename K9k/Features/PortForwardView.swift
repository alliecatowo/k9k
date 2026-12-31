import SwiftUI

struct PortForwardView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let resource: ResourceSummary
    @Binding var isPresented: Bool

    @State private var remotePort = "80"
    @State private var localPort = "0"
    @State private var isOpening = false
    @State private var openTask: Task<Void, Never>?
    @State private var validationError: String?
    @State private var access: AccessReview?

    private var isService: Bool { resource.kind == "Service" }

    private var matchingForwards: [ActivePortForward] {
        store.activePortForwards.filter { $0.matches(resource: resource) }
    }

    private var canStart: Bool {
        !isOpening && !store.isReadOnly && access?.allowed != false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Port Forward")
                    .font(.title2.weight(.semibold))
                Text("\(resource.kind) · \(resource.name) · \(resource.namespace ?? "default")")
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            }

            if store.isReadOnly {
                Label("Read-only Mode blocks starting or retrying port forwards.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let access, !access.allowed {
                Label(
                    SensitiveMetadataRedactor.redactText(access.reason ?? "pods/portforward is not authorized for this resource."),
                    systemImage: "xmark.shield.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            if !matchingForwards.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(matchingForwards) { active in
                            GroupBox {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(active.binding.endpoint)
                                        .font(.system(.body, design: .monospaced))
                                    Text(active.connectionState.detail)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(active.connectionState.isConnected ? .green : .orange)
                                    PortForwardActionBar(
                                        forward: active,
                                        copyTitle: "Copy Endpoint",
                                        openTitle: "Open in Browser",
                                        stopTitle: "Stop Forward"
                                    )
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
            }

            GroupBox(matchingForwards.isEmpty ? "Start Loopback Tunnel" : "Start Additional Forward") {
                Form {
                    TextField(isService ? "Service Port" : "Remote Pod Port", text: $remotePort)
                        .disabled(isOpening || store.isReadOnly)
                    TextField("Local Port (0 = automatic)", text: $localPort)
                        .disabled(isOpening || store.isReadOnly)
                    LabeledContent("Binding", value: "127.0.0.1 only")
                }
                .formStyle(.grouped)
            }

            if let validationError {
                Label(validationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button(matchingForwards.isEmpty ? "Cancel" : "Done") {
                    openTask?.cancel()
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if isOpening {
                    ProgressView().controlSize(.small)
                }
                Button("Start Forward") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart)
            }
        }
        .padding(24)
        .frame(width: 500)
        .onAppear {
            remotePort = Self.suggestedPort(for: resource)
        }
        .task {
            access = await store.portForwardAccess(for: resource)
        }
        .onDisappear {
            openTask?.cancel()
        }
    }

    private func start() {
        validationError = nil
        let remoteTrimmed = remotePort.trimmingCharacters(in: .whitespacesAndNewlines)
        let localTrimmed = localPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let remote = Int(remoteTrimmed), (1...65535).contains(remote) else {
            validationError = "Enter a valid remote port between 1 and 65535."
            return
        }
        guard let local = Int(localTrimmed), (0...65535).contains(local) else {
            validationError = "Enter a local port between 0 and 65535 (0 selects an automatic port)."
            return
        }
        guard !store.isReadOnly else {
            validationError = "Disable Read-only Mode before starting a port forward."
            return
        }
        isOpening = true
        openTask?.cancel()
        openTask = Task {
            defer { isOpening = false }
            let opened = await store.openPortForward(for: resource, remotePort: remote, localPort: local)
            guard !Task.isCancelled else { return }
            if opened == nil, let message = store.errorMessage {
                validationError = SensitiveMetadataRedactor.redactText(message)
                store.errorMessage = nil
            }
        }
    }

    static func suggestedPort(for resource: ResourceSummary) -> String {
        let spec = resource.raw?.objectValue?["spec"]?.objectValue
        if resource.kind == "Service",
           let port = spec?["ports"]?.arrayValue?.first?.objectValue?["port"]?.intValue,
           (1...65535).contains(port) {
            return String(port)
        }
        if resource.kind == "Pod",
           let containers = spec?["containers"]?.arrayValue {
            for container in containers {
                if let port = container.objectValue?["ports"]?.arrayValue?.first?.objectValue?["containerPort"]?.intValue,
                   (1...65535).contains(port) {
                    return String(port)
                }
            }
        }
        return "80"
    }
}
