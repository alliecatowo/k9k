import SwiftUI

/// Lets least-privilege operators scope to a specific namespace by name even
/// when Kubernetes denies cluster-wide `list namespaces`.
struct CustomNamespaceSheet: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Binding var isPresented: Bool
    @State private var namespaceName = ""
    @FocusState private var fieldFocused: Bool

    private var trimmed: String { namespaceName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isValid: Bool { NamespaceValidator.isValidDNS1123Label(trimmed) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Namespace Scope") {
                    TextField("Namespace name", text: $namespaceName, prompt: Text("e.g. team-a or k9k-fixtures"))
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .accessibilityIdentifier("customNamespace.textField")
                    Text("Use this when your RBAC role permits reading workloads in a specific namespace without cluster-wide namespace listing.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        .fixedSize(horizontal: false, vertical: true)
                    if !trimmed.isEmpty && !isValid {
                        Text("Namespace names must be lowercase letters, digits, or hyphens (1–63 characters, starting and ending with a letter or digit).")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.statusColor(for: "failed", contrast: colorSchemeContrast, colorScheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                Button("Use Namespace") {
                    if store.addCustomNamespace(trimmed) {
                        dismissSheet()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 440)
        .onExitCommand { dismissSheet() }
        .onAppear {
            if let suggested = store.selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines),
               NamespaceValidator.isValidDNS1123Label(suggested) {
                namespaceName = suggested
            }
            fieldFocused = true
        }
    }

    private func dismissSheet() {
        if accessibilityReduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { isPresented = false }
        } else {
            isPresented = false
        }
    }
}
