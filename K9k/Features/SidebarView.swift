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
                        .foregroundStyle(.secondary)
                }
                .font(.headline)
                .selectionDisabled(true)
                .help(clusterHeadlineHelp)
                .accessibilityIdentifier("sidebar.clusterHeadline")

                Label {
                    Text(statusTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } icon: {
                    Image(systemName: statusSymbol)
                }
                .font(statusFont)
                .foregroundStyle(statusColor)
                .selectionDisabled(true)
                .help(statusHelp)
                .accessibilityIdentifier("sidebar.connectionStatus")

                if store.isDisposableOnly {
                    Label {
                        Text("Disposable Session")
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } icon: {
                        Image(systemName: "shield.lefthalf.filled")
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .selectionDisabled(true)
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
                        Image(systemName: isForbidden ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .selectionDisabled(true)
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
                    .controlSize(.small)
                    .selectionDisabled(true)
                    .disabled(store.isLoading || store.isSelectingContext)
                    .accessibilityIdentifier("sidebar.reloadKubeconfig")
                }
            }

            resourceSection("Core", names: ["pods", "nodes", "namespaces", "events"])
            resourceSection("Workloads", names: ["deployments", "statefulsets", "daemonsets", "replicasets", "jobs", "cronjobs"])
            resourceSection("Networking", names: ["services", "ingresses", "networkpolicies", "endpointslices"])
            resourceSection("Configuration", names: ["configmaps", "secrets", "serviceaccounts"])
            resourceSection("Storage", names: ["persistentvolumeclaims", "persistentvolumes", "storageclasses"])
            resourceSection("Access", names: ["roles", "rolebindings", "clusterroles", "clusterrolebindings"])

            Section {
                Button(action: browseResources) {
                    HStack(spacing: 8) {
                        Label {
                            Text("Browse All Resources…")
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } icon: {
                            Image(systemName: "square.grid.2x2")
                        }
                        Spacer(minLength: 6)
                        Text("⌘K")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .selectionDisabled(true)
                .help("Open the resource catalog and command palette (⌘K)")
                .accessibilityLabel("Browse All Resources")
                .accessibilityHint("Open the resource picker and command palette")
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
    private func resourceSection(_ title: String, names: [String]) -> some View {
        let types = names.compactMap { preferredResource(named: $0) }
        if !types.isEmpty {
            Section(title) {
                ForEach(types) { type in
                    Label {
                        Text(Self.sidebarTitle(for: type))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } icon: {
                        Image(systemName: Self.symbolName(for: type))
                    }
                    .help(type.kind)
                    .accessibilityLabel(type.kind)
                    .tag(type)
                }
            }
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
            return "Connected · Read-only"
        }
        return store.connectionState.sidebarStatusTitle
    }

    private var statusHelp: String {
        if store.connectionState == .ready, store.isReadOnly {
            return "Connected in Read-only Mode. Mutating operations are blocked locally and in k9k-core (⌥⌘L)."
        }
        return statusTitle
    }

    private var statusSymbol: String {
        if store.connectionState == .ready, store.isReadOnly {
            return "lock.fill"
        }
        return store.connectionState.sidebarStatusSymbol
    }

    private var statusFont: Font {
        switch store.connectionState {
        case .ready, .connecting:
            .caption
        case .needsKubeconfig, .needsContextSelection, .invalidKubeconfig, .invalidContext, .authenticationFailed, .accessDenied, .unreachable:
            .caption.weight(.medium)
        }
    }

    private var statusColor: Color {
        switch store.connectionState {
        case .ready, .connecting: .secondary
        case .needsKubeconfig, .needsContextSelection: .accentColor
        case .invalidKubeconfig, .invalidContext, .authenticationFailed, .accessDenied: .orange
        case .unreachable: .red
        }
    }

    static func symbolName(for type: ResourceType) -> String {
        switch type.resource {
        case "pods": "shippingbox"
        case "nodes": "server.rack"
        case "namespaces": "square.stack.3d.up"
        case "events": "bell"
        case "deployments", "daemonsets", "statefulsets", "replicasets": "cube.box"
        case "jobs": "play.rectangle"
        case "cronjobs": "clock"
        case "services", "ingresses", "endpoints", "endpointslices": "point.3.connected.trianglepath.dotted"
        case "networkpolicies": "shield.lefthalf.filled"
        case "configmaps": "doc.text"
        case "secrets": "key"
        case "serviceaccounts": "person.badge.key"
        case "persistentvolumeclaims", "persistentvolumes", "storageclasses": "externaldrive"
        case "roles", "rolebindings", "clusterroles", "clusterrolebindings": "lock.shield"
        default: "cube"
        }
    }

}
