import AppKit
import SwiftUI

/// Native file picker shared by onboarding and Settings to bind K9k strictly to
/// a user-chosen kubeconfig file without copying credentials into app state.
@MainActor
enum KubeconfigFilePicker {
    static func chooseFile() -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose Kubeconfig File"
        panel.message = "K9k reads this kubeconfig through its bundled helper and never copies credentials into Swift."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Use Kubeconfig"
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }
}

/// First-run onboarding and connection-recovery surface displayed in the main
/// workspace whenever kubeconfig is missing/invalid, no context is active, or
/// cluster authentication/connectivity fails.
struct OnboardingRecoveryView: View {
    @Environment(ClusterStore.self) private var store
    let openContextManager: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                if store.isDisposableOnly {
                    disposableSessionBanner
                }
                actionButtons
                if let selectionError = store.contextSelectionError, !selectionError.isEmpty {
                    contextSelectionErrorSection(selectionError)
                }
                if let status = store.kubeconfigStatus, !status.diagnostics.isEmpty {
                    diagnosticsSection(status.diagnostics)
                }
                if let diagnostic = store.connectionDiagnostic {
                    connectionDiagnosticSection(diagnostic)
                }
                if !store.contexts.isEmpty {
                    availableContextsSection
                }
                if let status = store.kubeconfigStatus {
                    kubeconfigPathsSection(status)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(WindowBackgroundShapeStyle.windowBackground)
        .navigationTitle(headline)
    }

    private var headline: String {
        switch store.connectionState {
        case .connecting: "Connecting to Kubernetes…"
        case .needsKubeconfig:
            store.kubeconfigStatus?.state == "empty" ? "No Contexts in Kubeconfig" : "Connect a Kubernetes Cluster"
        case .invalidKubeconfig: "Kubeconfig Could Not Be Loaded"
        case .needsContextSelection: "Select a Kubernetes Context"
        case .invalidContext: "Current Kubeconfig Context Is Invalid"
        case .authenticationFailed: store.connectionDiagnostic?.title ?? "Authentication Failed"
        case .accessDenied: store.connectionDiagnostic?.title ?? "Cluster Access Denied"
        case .unreachable: store.connectionDiagnostic?.title ?? "Cluster Unreachable"
        case .ready: "Connected"
        }
    }

    private var summaryText: String {
        switch store.connectionState {
        case .connecting:
            "Inspecting kubeconfig and checking Kubernetes API discovery."
        case .needsKubeconfig:
            if store.kubeconfigStatus?.state == "empty" {
                "K9k loaded your kubeconfig file, but it does not define any contexts yet. Add a cluster context or choose another kubeconfig file."
            } else {
                "K9k did not find a kubeconfig file at the configured location. Choose an existing kubeconfig file or create one (for example with kind, minikube, or your cloud CLI) and reload."
            }
        case .invalidKubeconfig:
            store.kubeconfigStatus?.error ?? "K9k could not read or parse the configured kubeconfig file."
        case .needsContextSelection:
            "Your kubeconfig defines \(store.contexts.count) context\(store.contexts.count == 1 ? "" : "s"), but no current-context is selected. Choose one below to connect."
        case .invalidContext:
            store.kubeconfigStatus?.error ?? "The kubeconfig current-context cannot be loaded. Pick a working context below or inspect context references."
        case .authenticationFailed, .accessDenied, .unreachable:
            store.connectionDiagnostic?.explanation ?? "K9k could not reach the Kubernetes API server for the selected context."
        case .ready:
            ""
        }
    }

    private var symbolName: String {
        switch store.connectionState {
        case .connecting: "arrow.triangle.2.circlepath"
        case .needsKubeconfig: "doc.badge.gearshape"
        case .invalidKubeconfig, .invalidContext: "exclamationmark.triangle.fill"
        case .needsContextSelection: "server.rack"
        case .authenticationFailed: "key.slash"
        case .accessDenied: "hand.raised.fill"
        case .unreachable: "wifi.exclamationmark"
        case .ready: "checkmark.shield"
        }
    }

    private var symbolColor: Color {
        switch store.connectionState {
        case .connecting, .needsKubeconfig, .needsContextSelection: .accentColor
        case .invalidKubeconfig, .invalidContext, .authenticationFailed, .accessDenied: .orange
        case .unreachable: .red
        case .ready: .green
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            if store.connectionState == .connecting {
                ProgressView()
                    .controlSize(.regular)
                    .frame(width: 32, height: 32)
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(symbolColor)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(.title2.weight(.semibold))
                Text(summaryText)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var disposableSessionBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Disposable-Only Session")
                    .font(.callout.weight(.semibold))
                Text("Personal preferences and ~/.kube/config are isolated and never read or modified. Choose an explicit disposable kubeconfig file to connect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("onboarding.disposableBanner")
    }

    private func contextSelectionErrorSection(_ message: String) -> some View {
        GroupBox("Context Connection Notice") {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Dismiss") { store.contextSelectionError = nil }
                    .controlSize(.small)
            }
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("onboarding.contextSelectionError")
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                Task { await store.reloadKubeconfig() }
            } label: {
                Label(store.connectionState == .unreachable || store.connectionState == .authenticationFailed || store.connectionState == .accessDenied ? "Retry Connection" : "Reload Kubeconfig", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isLoading || store.isSelectingContext)
            .accessibilityIdentifier("onboarding.reloadButton")

            Button {
                if let path = KubeconfigFilePicker.chooseFile() {
                    Task { await store.reloadKubeconfig(path: path) }
                }
            } label: {
                Label("Choose Kubeconfig…", systemImage: "folder")
            }
            .disabled(store.isLoading || store.isSelectingContext)
            .accessibilityIdentifier("onboarding.chooseKubeconfigButton")

            if store.explicitKubeconfigPath != nil && !store.isDisposableOnly {
                Button("Use Default Kubeconfig") {
                    Task { await store.reloadKubeconfig(useDefault: true) }
                }
                .disabled(store.isLoading || store.isSelectingContext)
                .accessibilityIdentifier("onboarding.useDefaultButton")
            }

            if !store.contexts.isEmpty {
                Button("Manage Contexts…", action: openContextManager)
                    .disabled(store.isLoading || store.isSelectingContext)
                    .accessibilityIdentifier("onboarding.manageContextsButton")
            }
        }
    }

    private func diagnosticsSection(_ diagnostics: [KubeconfigDiagnostic]) -> some View {
        GroupBox("Diagnostics") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(diagnostics) { diagnostic in
                    Label {
                        Text(diagnostic.message)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: diagnostic.symbolName)
                            .foregroundStyle(diagnostic.severity == "error" ? .red : .orange)
                    }
                    .font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func connectionDiagnosticSection(_ diagnostic: OperationalDiagnostic) -> some View {
        GroupBox("Recovery Details") {
            VStack(alignment: .leading, spacing: 8) {
                Text(diagnostic.recoveryHint)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if !diagnostic.rawDetail.isEmpty {
                    Text(diagnostic.rawDetail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private var availableContextsSection: some View {
        GroupBox("Available Contexts") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(store.contexts) { context in
                    let isInvalidCurrent = store.connectionState == .invalidContext
                        && store.kubeconfigStatus?.currentContext == context.name
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(context.name)
                                    .fontWeight(context.id == store.selectedContext?.id ? .semibold : .medium)
                                if isInvalidCurrent {
                                    Text("Invalid Current")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                }
                            }
                            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)\(context.namespace?.isEmpty == false ? " · Namespace: \(context.namespace!)" : "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isInvalidCurrent {
                            Button("Inspect…", action: openContextManager)
                                .disabled(store.isLoading || store.isSelectingContext)
                        }
                        Button("Connect") {
                            Task { await store.selectContext(context) }
                        }
                        .disabled(store.isLoading || store.isSelectingContext)
                    }
                    if context.id != store.contexts.last?.id {
                        Divider()
                    }
                }
                Text("Only context, cluster, and user reference names are shown. Credentials and cluster endpoints remain inside kubeconfig.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func kubeconfigPathsSection(_ status: KubeconfigStatus) -> some View {
        GroupBox("Kubeconfig Source (\(status.sourceDisplayName))") {
            VStack(alignment: .leading, spacing: 6) {
                if status.paths.isEmpty {
                    Text("No kubeconfig paths configured.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(status.paths) { file in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: file.exists && file.readable ? "checkmark.circle.fill" : (file.exists ? "exclamationmark.triangle.fill" : "xmark.circle"))
                                .foregroundStyle(file.exists && file.readable ? .green : (file.exists ? .orange : .secondary))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.path)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                if let error = file.error, !error.isEmpty {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                } else if !file.exists {
                                    Text("File does not exist")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }
}

/// Compact inline recovery strip for non-blocking permission or watch limits
/// (for example when cluster-wide `list namespaces` or `watch` is forbidden
/// while namespace-scoped browsing still works).
struct InlineRecoveryBanner: View {
    let diagnostic: OperationalDiagnostic
    var secondaryActionTitle: String? = nil
    var onSecondaryAction: (() -> Void)? = nil
    var onCheckAccess: ((AccessCheckPrefill) -> Void)? = nil
    var onRetry: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: diagnostic.category == .forbidden ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(diagnostic.title)
                    .font(.callout.weight(.semibold))
                Text(diagnostic.recoveryHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if let title = secondaryActionTitle, let action = onSecondaryAction {
                    Button(title, action: action)
                        .controlSize(.small)
                }
                if let prefill = diagnostic.accessCheckPrefill, let onCheckAccess {
                    Button("Check Access…") { onCheckAccess(prefill) }
                        .controlSize(.small)
                }
                if diagnostic.canRetry, let onRetry {
                    Button("Retry", action: onRetry)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}

/// Full-pane inline recovery view for forbidden/failed list, events, raw object,
/// or pod log panes so errors are never hidden behind modal alerts or blank views.
struct PermissionRecoveryEmptyView: View {
    let diagnostic: OperationalDiagnostic
    var onSwitchToNamespace: ((String) -> Void)? = nil
    var onEnterCustomNamespace: (() -> Void)? = nil
    var onSwitchToCurrentLogs: (() -> Void)? = nil
    var onSwitchContext: (() -> Void)? = nil
    var onChooseKubeconfig: (() -> Void)? = nil
    var onCheckAccess: ((AccessCheckPrefill) -> Void)? = nil
    var onRetry: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: symbolName)
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(diagnostic.category == .forbidden ? .orange : .secondary)
                    .accessibilityHidden(true)
                Text(diagnostic.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(diagnostic.explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(diagnostic.recoveryHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if let suggested = diagnostic.suggestedNamespace, let onSwitchToNamespace {
                        Button("Use Namespace “\(suggested)”") {
                            onSwitchToNamespace(suggested)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if diagnostic.canSwitchToCurrentLogs, let onSwitchToCurrentLogs {
                        Button("View Current Container Logs", action: onSwitchToCurrentLogs)
                            .buttonStyle(.borderedProminent)
                    }
                    if let onEnterCustomNamespace {
                        Button("Enter Namespace…", action: onEnterCustomNamespace)
                    }
                    if let prefill = diagnostic.accessCheckPrefill, let onCheckAccess {
                        Button("Check Access…") { onCheckAccess(prefill) }
                    }
                    if diagnostic.canSwitchContext, let onSwitchContext {
                        Button("Switch Context…", action: onSwitchContext)
                    }
                    if diagnostic.canChooseKubeconfig, let onChooseKubeconfig {
                        Button("Choose Kubeconfig…", action: onChooseKubeconfig)
                    }
                    if diagnostic.canRetry, let onRetry {
                        Button("Retry", action: onRetry)
                    }
                }
                .padding(.top, 2)

                if !diagnostic.rawDetail.isEmpty {
                    Text(diagnostic.rawDetail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: 520, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    private var symbolName: String {
        switch diagnostic.category {
        case .forbidden: "hand.raised.fill"
        case .unauthorized: "key.slash"
        case .notFound: "doc.questionmark"
        default: "exclamationmark.triangle"
        }
    }
}

/// Lets least-privilege operators scope to a specific namespace by name even
/// when Kubernetes denies cluster-wide `list namespaces`.
struct CustomNamespaceSheet: View {
    @Environment(ClusterStore.self) private var store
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
                        .foregroundStyle(.secondary)
                    if !trimmed.isEmpty && !isValid {
                        Text("Namespace names must be lowercase letters, digits, or hyphens (1–63 characters, starting and ending with a letter or digit).")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Use Namespace") {
                    if store.addCustomNamespace(trimmed) {
                        isPresented = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 440)
        .onAppear {
            if let suggested = store.selectedContext?.namespace, !suggested.isEmpty {
                namespaceName = suggested
            }
            fieldFocused = true
        }
    }
}
