import SwiftUI

struct SidebarView: View {
    @Environment(ClusterStore.self) private var store
    @Binding var selectedResourceType: ResourceType?
    let browseResources: () -> Void

    var body: some View {
        List(selection: resourceSelection) {
            Section("Cluster") {
                Label(clusterHeadline, systemImage: "server.rack")
                    .font(.headline)
                    .accessibilityIdentifier("sidebar.clusterHeadline")
                Label(statusTitle, systemImage: statusSymbol)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .accessibilityIdentifier("sidebar.connectionStatus")
                if store.isDisposableOnly {
                    Label("Disposable Session", systemImage: "shield.lefthalf.filled")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Disposable-only mode is active. Personal settings and ~/.kube/config are never read or modified.")
                        .accessibilityLabel("Disposable-only session; personal settings and ~/.kube are untouched")
                        .accessibilityIdentifier("sidebar.disposableBadge")
                }
                if store.connectionState == .ready, store.namespaceDiagnostic != nil {
                    Label("Scoped Namespace Access", systemImage: "hand.raised")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if store.connectionState != .ready && store.connectionState != .connecting {
                    Button {
                        Task { await store.reloadKubeconfig() }
                    } label: {
                        Label("Reload Kubeconfig", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.isLoading || store.isSelectingContext)
                    .accessibilityIdentifier("sidebar.reloadKubeconfig")
                }
                resourceRows(["pods", "nodes", "namespaces", "events"])
            }
            Section("Workloads") {
                resourceRows(["deployments", "statefulsets", "daemonsets", "replicasets", "jobs", "cronjobs"])
            }
            Section("Networking") {
                resourceRows(["services", "ingresses", "networkpolicies", "endpointslices"])
            }
            Section("Configuration") {
                resourceRows(["configmaps", "secrets", "serviceaccounts"])
            }
            Section("Storage") {
                resourceRows(["persistentvolumeclaims", "persistentvolumes", "storageclasses"])
            }
            Section("Access") {
                resourceRows(["roles", "rolebindings", "clusterroles", "clusterrolebindings"])
            }
            Section {
                Button(action: browseResources) {
                    Label("Browse All Resources…", systemImage: "square.grid.2x2")
                }
                .accessibilityHint("Open the resource picker")
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("K9k")
    }

    /// Sidebar selection is routed through the store rather than assigning the
    /// binding directly. Besides clearing stale GVR-specific selectors, this
    /// makes palette, sidebar, and history navigation share one state path.
    private var resourceSelection: Binding<ResourceType?> {
        Binding(
            get: { selectedResourceType },
            set: { newValue in
                guard let newValue else {
                    selectedResourceType = nil
                    return
                }
                Task { await store.selectResourceType(newValue) }
            }
        )
    }

    @ViewBuilder
    private func resourceRows(_ names: [String]) -> some View {
        ForEach(names.compactMap { preferredResource(named: $0) }) { type in
            Label(type.kind, systemImage: icon(for: type))
                .tag(type)
        }
    }

    private func preferredResource(named name: String) -> ResourceType? {
        let candidates = store.discoveredResources.filter { $0.resource == name }
        return candidates.first(where: { $0.group.isEmpty }) ?? candidates.first
    }

    private var clusterHeadline: String {
        if let name = store.selectedContext?.name, !name.isEmpty { return name }
        return store.connectionState == .connecting ? "Connecting…" : "No Cluster"
    }

    private var statusTitle: String {
        if store.connectionState == .ready, store.isReadOnly {
            return "Read-only"
        }
        return store.connectionState.sidebarStatusTitle
    }

    private var statusSymbol: String {
        if store.connectionState == .ready, store.isReadOnly {
            return "lock.fill"
        }
        return store.connectionState.sidebarStatusSymbol
    }

    private var statusColor: Color {
        switch store.connectionState {
        case .ready, .connecting: .secondary
        case .needsKubeconfig, .needsContextSelection: .accentColor
        case .invalidKubeconfig, .invalidContext, .authenticationFailed, .accessDenied: .orange
        case .unreachable: .red
        }
    }

    private func icon(for type: ResourceType) -> String {
        switch type.resource {
        case "pods": "shippingbox"
        case "deployments", "daemonsets", "statefulsets", "replicasets": "cube.box"
        case "services", "ingresses", "endpoints": "point.3.connected.trianglepath.dotted"
        case "configmaps", "secrets": "doc.text"
        case "persistentvolumeclaims", "persistentvolumes", "storageclasses": "externaldrive"
        case "roles", "rolebindings", "clusterroles", "clusterrolebindings", "serviceaccounts": "lock.shield"
        case "nodes": "server.rack"
        default: "cube"
        }
    }

}
