import SwiftUI

/// Centralized contrast-aware semantic status colors, symbols, resource icons,
/// and concrete `Table` cell views for Issue #35 legibility across macOS Accent
/// Colors (Pink/Blue/Graphite), Light/Dark appearances, focused vs. inactive
/// selections, and Increased Contrast.
enum ResourceStatusStyle {
    static func statusSymbol(for status: String) -> String? {
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available": "checkmark.circle.fill"
        case "succeeded", "completed": "checkmark.circle"
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted": "xmark.circle.fill"
        case "pending", "terminating", "progressing", "containercreating", "podinitializing": "clock.fill"
        default: nil
        }
    }

    static func statusColor(
        for status: String,
        contrast: ColorSchemeContrast,
        colorScheme: ColorScheme
    ) -> Color {
        let isIncreased = contrast == .increased
        let isDark = colorScheme == .dark
        switch status.lowercased() {
        case "running", "active", "bound", "ready", "healthy", "available":
            if isIncreased {
                return isDark
                    ? Color(red: 0.42, green: 0.92, blue: 0.56)
                    : Color(red: 0.0, green: 0.45, blue: 0.16)
            }
            return .green
        case "failed", "error", "unknown", "notready", "crashloopbackoff", "imagepullbackoff", "errimagepull", "oomkilled", "evicted":
            if isIncreased {
                return isDark
                    ? Color(red: 1.0, green: 0.48, blue: 0.46)
                    : Color(red: 0.72, green: 0.10, blue: 0.10)
            }
            return .red
        case "pending", "terminating", "progressing", "containercreating", "podinitializing":
            if isIncreased {
                return isDark
                    ? Color(red: 1.0, green: 0.74, blue: 0.34)
                    : Color(red: 0.68, green: 0.34, blue: 0.0)
            }
            return .orange
        default:
            return secondaryTextColor(contrast: contrast)
        }
    }

    static func secondaryTextColor(contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? .primary : .secondary
    }

    static func warningColor(contrast: ColorSchemeContrast, colorScheme: ColorScheme) -> Color {
        guard contrast == .increased else { return .orange }
        return colorScheme == .dark
            ? Color(red: 1.0, green: 0.74, blue: 0.34)
            : Color(red: 0.68, green: 0.34, blue: 0.0)
    }

    static func symbolName(forResource resource: String) -> String {
        switch resource.lowercased() {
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

    static func symbolName(forKind kind: String) -> String {
        switch kind {
        case "Pod": "shippingbox"
        case "Node": "server.rack"
        case "Namespace": "square.stack.3d.up"
        case "Event": "bell"
        case "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet": "cube.box"
        case "Job": "play.rectangle"
        case "CronJob": "clock"
        case "Service", "Ingress", "Endpoints", "EndpointSlice": "point.3.connected.trianglepath.dotted"
        case "NetworkPolicy": "shield.lefthalf.filled"
        case "ConfigMap": "doc.text"
        case "Secret": "key"
        case "ServiceAccount": "person.badge.key"
        case "PersistentVolume", "PersistentVolumeClaim", "StorageClass": "externaldrive"
        case "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding": "lock.shield"
        default: "cube"
        }
    }
}

/// Concrete (non-type-erased) `Table` cell views observing macOS
/// `backgroundProminence`, `colorSchemeContrast`, and `colorScheme` so
/// emphasized accent selections (Pink, Blue, Graphite) and inactive gray
/// selections stay legible without reading `store.selectedResources` in cells.
struct ResourceBrowserCell: View {
    let column: K9sViewColumn
    let resource: ResourceSummary
    let showsNamespaceSubtitle: Bool

    var body: some View {
        switch column.source {
        case .name:
            ResourceNameCell(
                name: resource.name,
                namespace: showsNamespaceSubtitle ? resource.namespace : nil
            )
        case .status:
            ResourceStatusCell(
                value: column.value(for: resource),
                status: resource.status,
                rightAligned: column.rightAligned
            )
        default:
            ResourceValueCell(
                value: column.value(for: resource),
                source: column.source,
                rightAligned: column.rightAligned
            )
        }
    }
}

struct ResourceNameCell: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let name: String
    let namespace: String?

    var body: some View {
        let isEmphasized = backgroundProminence == .increased
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .fontWeight(.medium)
                .foregroundStyle(isEmphasized ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
            if let namespace, !namespace.isEmpty {
                Text(namespace)
                    .font(.caption)
                    .foregroundStyle(
                        isEmphasized
                            ? Color(nsColor: .alternateSelectedControlTextColor).opacity(colorSchemeContrast == .increased ? 1.0 : 0.9)
                            : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(namespace)
            }
        }
    }
}

struct ResourceStatusCell: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    let value: String
    let status: String
    let rightAligned: Bool

    var body: some View {
        let isEmphasized = backgroundProminence == .increased
        let color: Color = isEmphasized
            ? Color(nsColor: .alternateSelectedControlTextColor)
            : ResourceStatusStyle.statusColor(for: status, contrast: colorSchemeContrast, colorScheme: colorScheme)
        HStack(spacing: 5) {
            if let symbol = ResourceStatusStyle.statusSymbol(for: status) {
                Image(systemName: symbol)
                    .font(.caption2)
                    .accessibilityHidden(true)
            }
            Text(value)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: rightAligned ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(value)
        .help(value)
    }
}

struct ResourceValueCell: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    let value: String
    let source: K9sViewColumn.Source
    let rightAligned: Bool

    var body: some View {
        Text(value)
            .foregroundStyle(backgroundProminence == .increased ? Color(nsColor: .alternateSelectedControlTextColor) : .primary)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(truncationMode)
            .multilineTextAlignment(rightAligned ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: rightAligned ? .trailing : .leading)
            .help(value)
    }

    private var truncationMode: Text.TruncationMode {
        switch source {
        case .name, .namespace, .uid, .projection, .labels:
            .middle
        default:
            .tail
        }
    }
}
