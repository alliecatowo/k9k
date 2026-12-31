import SwiftUI

struct PortForwardListView: View {
    private struct BenchmarkTarget: Identifiable {
        let id: ActivePortForward.ID
    }

    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Binding var isPresented: Bool
    let benchmarkHistory: BenchmarkHistoryStore
    @State private var benchmarkTarget: BenchmarkTarget?

    var body: some View {
        NavigationStack {
            Group {
                if store.activePortForwards.isEmpty {
                    ContentUnavailableView(
                        "No Active Forwards",
                        systemImage: "network",
                        description: Text("Pod and Service port forwards started in K9k remain available here until you stop them.")
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(store.activePortForwards) { forward in
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(forward.binding.endpoint)
                                        .font(.system(.body, design: .monospaced))
                                    Text("\(forward.binding.namespace) · loopback only")
                                        .font(.caption)
                                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                                    Text(forward.connectionState.detail)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(forward.connectionState.isConnected ? .green : .orange)
                                    PortForwardActionBar(
                                        forward: forward,
                                        onBenchmark: { benchmarkTarget = BenchmarkTarget(id: forward.id) }
                                    )
                                    .accessibilityElement(children: .contain)
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Divider()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Active Port Forwards")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { isPresented = false }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 580, minHeight: 360)
        .sheet(item: $benchmarkTarget) { target in
            HTTPBenchmarkView(forwardID: target.id, history: benchmarkHistory)
        }
    }
}
