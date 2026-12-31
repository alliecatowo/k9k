import AppKit
import SwiftUI

/// Shared action bar for an active loopback port forward, providing safe IPv6
/// URL handling, copy confirmation feedback, optional benchmarking, read-only
/// aware retry, and stop controls.
struct PortForwardActionBar: View {
    @Environment(ClusterStore.self) private var store
    let forward: ActivePortForward
    var onBenchmark: (() -> Void)? = nil
    var copyTitle = "Copy"
    var openTitle = "Open"
    var stopTitle = "Stop"

    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        HStack {
            Button {
                let text = forward.binding.loopbackURL?.absoluteString ?? forward.binding.loopbackHostPort
                SensitivePasteboard.copy(text, concealed: false)
                didCopy = true
                copyResetTask?.cancel()
                copyResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    didCopy = false
                    copyResetTask = nil
                }
            } label: {
                if didCopy {
                    Label("Copied", systemImage: "checkmark")
                } else {
                    Text(copyTitle)
                }
            }
            .disabled(!forward.connectionState.isConnected)
            .accessibilityLabel(didCopy ? "Copied loopback endpoint" : copyTitle)

            Button(openTitle) {
                guard let url = forward.binding.loopbackURL else { return }
                NSWorkspace.shared.open(url)
            }
            .disabled(!forward.connectionState.isConnected || forward.binding.loopbackURL == nil)
            .accessibilityLabel(openTitle)

            if let onBenchmark {
                Button("Benchmark…", action: onBenchmark)
                    .disabled(!forward.connectionState.isConnected)
                    .accessibilityLabel("Benchmark loopback forward")
            }

            Spacer()

            if !forward.connectionState.isConnected {
                Button("Retry Now") { store.retryPortForward(id: forward.id) }
                    .disabled(store.isReadOnly)
                    .help(store.isReadOnly ? "Disable Read-only Mode to reopen port forwards." : "Retry this port forward immediately")
            }

            Button(stopTitle, role: .destructive) {
                Task { await store.closePortForward(id: forward.id) }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }
}
