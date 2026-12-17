import SwiftUI

struct SidebarView: View {
    @Environment(ClusterStore.self) private var store
    @Binding var selectedResourceType: ResourceType?
    let browseResources: () -> Void

    var body: some View {
        List(selection: resourceSelection) {
            Section("Cluster") {
                Label {
                    Text(clusterHeadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "server.rack")
                }
                .font(.headline)
                .help(clusterHeadlineHelp)
                .accessibilityIdentifier("sidebar.clusterHeadline")
                Label {
                    Text(statusTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } icon: {
                    Image(systemName: statusSymbol)
                }
                .font(.caption)
                .foregroundStyle(statusColor)
                .help(statusTitle)
                .accessibilityIdentifier("sidebar.connectionStatus")
                if store.isDisposableOnly {
                    Label {
                        Text("Disposable Session")
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } icon: {
                        Image(systemName: "shield.lefthalf.filled")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("Disposable-only mode is active. Personal settings and ~/.kube/config are never read or modified.")
                    .accessibilityLabel("Disposable-only session; personal settings and ~/.kube are untouched")
                    .accessibilityIdentifier("sidebar.disposableBadge")
                }
                if store.connectionState == .ready, let nsDiagnostic = store.namespaceDiagnostic {
                    let isForbidden = nsDiagnostic.category == .forbidden
                    Label {
                        Text(isForbidden ? "Scoped Namespace" : "Namespace Limit")
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } icon: {
                        Image(systemName: isForbidden ? "hand.raised" : "exclamationmark.triangle")
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help(isForbidden
                        ? "Cluster-wide namespace listing is restricted; using scoped namespace access."
                        : "Namespace list could not be loaded; using fallback or custom namespace scope.")
                    .accessibilityLabel(isForbidden ? "Scoped Namespace Access" : "Namespace List Limited")
                }
                if store.connectionState != .ready && store.connectionState != .connecting {
                    let recoveryLabel = (store.connectionState == .unreachable || store.connectionState == .authenticationFailed || store.connectionState == .accessDenied)
                        ? "Retry Connection"
                        : "Reload Kubeconfig"
                    Button {
                        Task { await store.reloadKubeconfig() }
                    } label: {
                        Label(recoveryLabel, systemImage: "arrow.clockwise")
                            .lineLimit(1)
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
                        .lineLimit(1)
                }
                .help("Open the resource catalog and command palette (⌘K)")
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
            Label {
                Text(Self.sidebarTitle(for: type))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } icon: {
                Image(systemName: icon(for: type))
            }
            .help(type.kind)
            .accessibilityLabel(type.kind)
            .tag(type)
        }
    }

    /// Concise, unambiguous native macOS sidebar titles so paired Kubernetes
    /// kinds (e.g. PersistentVolumeClaim vs PersistentVolume, ClusterRole vs
    /// ClusterRoleBinding) never collide or truncate identically when narrow.
    /// Full Kubernetes Kind names remain available via `.help` and VoiceOver.
    static func sidebarTitle(for type: ResourceType) -> String {
        switch type.resource {
        case "pods": "Pods"
        case "nodes": "Nodes"
        case "namespaces": "Namespaces"
        case "events": "Events"
        case "deployments": "Deployments"
        case "statefulsets": "StatefulSets"
        case "daemonsets": "DaemonSets"
        case "replicasets": "ReplicaSets"
        case "jobs": "Jobs"
        case "cronjobs": "CronJobs"
        case "services": "Services"
        case "ingresses": "Ingresses"
        case "networkpolicies": "Network Policies"
        case "endpointslices": "Endpoint Slices"
        case "configmaps": "ConfigMaps"
        case "secrets": "Secrets"
        case "serviceaccounts": "Service Accounts"
        case "persistentvolumeclaims": "Volume Claims"
        case "persistentvolumes": "Volumes"
        case "storageclasses": "Storage Classes"
        case "roles": "Roles"
        case "rolebindings": "Role Bindings"
        case "clusterroles": "Cluster Roles"
        case "clusterrolebindings": "Cluster Bindings"
        default: type.kind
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

    private var clusterHeadlineHelp: String {
        guard let context = store.selectedContext, !context.name.isEmpty else {
            return clusterHeadline
        }
        if !context.cluster.isEmpty, context.cluster != context.name {
            return "Context: \(context.name) (Cluster: \(context.cluster))"
        }
        return "Context: \(context.name)"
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
        case "services", "ingresses", "endpoints", "endpointslices": "point.3.connected.trianglepath.dotted"
        case "networkpolicies": "shield.lefthalf.filled"
        case "configmaps", "secrets": "doc.text"
        case "persistentvolumeclaims", "persistentvolumes", "storageclasses": "externaldrive"
        case "roles", "rolebindings", "clusterroles", "clusterrolebindings", "serviceaccounts": "lock.shield"
        case "nodes": "server.rack"
        default: "cube"
        }
    }

}
