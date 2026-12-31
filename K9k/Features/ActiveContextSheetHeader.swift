import SwiftUI

/// Shared header for context-dependent diagnostic and RBAC sheets. Displays
/// active context metadata safely without force-unwrapping optional namespaces
/// and wires standard Escape dismissal.
struct ActiveContextSheetHeader: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let title: String
    let subtitle: String
    let disconnectedMessage: String
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                if store.connectionState == .ready, let context = store.selectedContext {
                    let namespaceSuffix: String = {
                        if let ns = context.namespace, !ns.isEmpty {
                            return " · Default namespace: \(ns)"
                        }
                        return ""
                    }()
                    Text("Active context: \(context.name)\(namespaceSuffix)")
                        .font(.caption2)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                } else {
                    Label(disconnectedMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button("Close", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding()
    }
}
