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
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                if store.isDisposableOnly {
                    disposableSessionBanner
                }
                actionButtons
                if let selectionError = store.contextSelectionError, !selectionError.isEmpty {
                    contextSelectionErrorSection(selectionError)
                }
                if let status = store.kubeconfigStatus,
                   shouldShowDiagnosticsSection(status) {
                    diagnosticsSection(status)
                }
                if let diagnostic = store.connectionDiagnostic,
                   shouldShowConnectionDiagnosticSection(diagnostic) {
                    connectionDiagnosticSection(diagnostic)
                }
                if !store.contexts.isEmpty {
                    availableContextsSection
                }
                if let status = store.kubeconfigStatus {
                    kubeconfigPathsSection(status)
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(WindowBackgroundShapeStyle.windowBackground)
        .navigationTitle(headline)
    }

    private var disposablePolicyDiagnostic: KubeconfigDiagnostic? {
        store.kubeconfigStatus?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })
    }

    private var isDisposablePolicyBlocked: Bool {
        disposablePolicyDiagnostic != nil
    }

    private func shouldShowDiagnosticsSection(_ status: KubeconfigStatus) -> Bool {
        let hasErrorText = !(status.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if store.connectionState == .invalidKubeconfig || store.connectionState == .invalidContext {
            return !status.diagnostics.isEmpty || hasErrorText
        }
        let actionableDiagnostics = status.diagnostics.filter {
            $0.code != "disposable_kubeconfig_required" && $0.code != "current_context_unset"
        }
        return !actionableDiagnostics.isEmpty
    }

    private var headline: String {
        switch store.connectionState {
        case .connecting: "Connecting to Kubernetes…"
        case .needsKubeconfig:
            store.kubeconfigStatus?.state == "empty" ? "No Contexts in Kubeconfig" : "Connect a Kubernetes Cluster"
        case .invalidKubeconfig: "Kubeconfig Could Not Be Loaded"
        case .needsContextSelection: "Select a Kubernetes Context"
        case .invalidContext:
            isDisposablePolicyBlocked ? "Context Blocked by Disposable-Only Policy" : "Current Kubeconfig Context Is Invalid"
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
            } else if store.isDisposableOnly {
                "Choose an explicit disposable kubeconfig file outside ~/.kube pointing to a loopback HTTPS cluster (127.0.0.1 or [::1]), or reload once one is configured."
            } else {
                "K9k did not find a kubeconfig file at the configured location. Choose an existing kubeconfig file or create one (for example with kind, minikube, or your cloud CLI) and reload."
            }
        case .invalidKubeconfig:
            "K9k could not read or parse the configured kubeconfig file. Choose another file or inspect technical details below."
        case .needsContextSelection:
            "Your kubeconfig defines \(store.contexts.count) context\(store.contexts.count == 1 ? "" : "s"), but no current-context is selected. Choose one below to connect."
        case .invalidContext:
            if isDisposablePolicyBlocked {
                "Disposable-only mode only connects to explicit loopback HTTPS clusters (127.0.0.1 or [::1]) without proxies, exec authentication, or external credential files."
            } else {
                "The kubeconfig current-context cannot be loaded. Pick a working context below or inspect context references."
            }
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
        HStack(alignment: .top, spacing: 12) {
            if store.connectionState == .connecting {
                ProgressView()
                    .controlSize(.regular)
                    .frame(width: 28, height: 28)
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(symbolColor)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.title3.weight(.semibold))
                Text(summaryText)
                    .font(.callout)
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
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Dismiss") { store.contextSelectionError = nil }
                    .controlSize(.small)
                    .fixedSize()
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("onboarding.contextSelectionError")
    }

    private var actionButtons: some View {
        WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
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

    private func diagnosticsSection(_ status: KubeconfigStatus) -> some View {
        let count = status.diagnostics.count
        let summary = count > 0
            ? "\(count) kubeconfig \(count == 1 ? "issue" : "issues") reported. Expand Technical Details to inspect parser and reference messages."
            : "Kubeconfig validation reported an error. Expand Technical Details to inspect the raw message."
        return GroupBox("Diagnostics") {
            VStack(alignment: .leading, spacing: 6) {
                if store.connectionState == .invalidContext, let blocked = disposablePolicyDiagnostic {
                    Label {
                        Text(blocked.message)
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "shield.slash.fill")
                            .foregroundStyle(.orange)
                    }
                } else {
                    Label {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: status.diagnostics.contains(where: { $0.severity == "error" }) ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                            .foregroundStyle(status.diagnostics.contains(where: { $0.severity == "error" }) ? .red : .orange)
                    }
                }
                KubeconfigDiagnosticsDisclosure(error: status.error, diagnostics: status.diagnostics)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private func shouldShowConnectionDiagnosticSection(_ diagnostic: OperationalDiagnostic) -> Bool {
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDistinctHint = !hint.isEmpty && hint.caseInsensitiveCompare(explanation) != .orderedSame
        let hasRawDetail = !diagnostic.rawDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasDistinctHint || hasRawDetail
    }

    private func connectionDiagnosticSection(_ diagnostic: OperationalDiagnostic) -> some View {
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsHint = !hint.isEmpty && hint.caseInsensitiveCompare(explanation) != .orderedSame
        return GroupBox("Recovery Details") {
            VStack(alignment: .leading, spacing: 6) {
                if showsHint {
                    Text(hint)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic, includeExplanation: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private var availableContextsSection: some View {
        GroupBox("Available Contexts") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(store.contexts) { context in
                    let isInvalidCurrent = store.connectionState == .invalidContext
                        && store.kubeconfigStatus?.currentContext == context.name
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(context.name)
                                    .fontWeight(context.id == store.selectedContext?.id ? .semibold : .medium)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(context.name)
                                if isInvalidCurrent {
                                    Text(isDisposablePolicyBlocked ? "Blocked" : "Invalid Current")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                        .fixedSize()
                                }
                            }
                            Text("Cluster: \(context.cluster.isEmpty ? "—" : context.cluster) · User: \(context.user.isEmpty ? "—" : context.user)\(context.namespace?.isEmpty == false ? " · Namespace: \(context.namespace!)" : "")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 6) {
                            if isInvalidCurrent {
                                Button("Inspect…", action: openContextManager)
                                    .controlSize(.small)
                                    .disabled(store.isLoading || store.isSelectingContext)
                                    .fixedSize()
                            }
                            Button("Connect") {
                                Task { await store.selectContext(context) }
                            }
                            .controlSize(.small)
                            .disabled(store.isLoading || store.isSelectingContext)
                            .fixedSize()
                        }
                    }
                    if context.id != store.contexts.last?.id {
                        Divider()
                    }
                }
                Text("Only context, cluster, and user reference names are shown. Credentials and cluster endpoints remain inside kubeconfig.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                                    .fixedSize(horizontal: false, vertical: true)
                                if let error = file.error, !error.isEmpty {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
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
        let subtitle = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: diagnostic.category == .forbidden ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(diagnostic.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !subtitle.isEmpty, subtitle.caseInsensitiveCompare(diagnostic.title) != .orderedSame {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(OperationalDiagnosticPresentation.bannerTooltip(for: diagnostic))
            HStack(spacing: 6) {
                if let title = secondaryActionTitle, let action = onSecondaryAction {
                    Button(title, action: action)
                        .controlSize(.small)
                        .fixedSize()
                }
                if let prefill = diagnostic.accessCheckPrefill, let onCheckAccess {
                    Button("Check Access…") { onCheckAccess(prefill) }
                        .controlSize(.small)
                        .fixedSize()
                }
                if diagnostic.canRetry, let onRetry {
                    Button("Retry", action: onRetry)
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
        .overlay(alignment: .top) { Divider() }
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
        let guidance = OperationalDiagnosticPresentation.conciseGuidance(for: diagnostic)
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(diagnostic.category == .forbidden ? .orange : .secondary)
                    .accessibilityHidden(true)
                Text(diagnostic.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if !guidance.isEmpty {
                    Text(guidance)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                WrappingHStackLayout(alignment: .center, horizontalSpacing: 8, verticalSpacing: 6) {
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
                .controlSize(.small)
                .padding(.top, 2)

                DiagnosticTechnicalDetailsDisclosure(diagnostic: diagnostic)
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.top, 4)
            }
            .padding(18)
            .frame(maxWidth: 480)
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

/// Shared plain-English diagnostic presentation helpers so permission and error
/// surfaces stay scannable without stacking redundant prose or raw error walls.
enum OperationalDiagnosticPresentation {
    static func conciseGuidance(for diagnostic: OperationalDiagnostic) -> String {
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hint.isEmpty { return hint }
        return explanation
    }

    static func supplementalExplanation(for diagnostic: OperationalDiagnostic) -> String? {
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !explanation.isEmpty,
              !hint.isEmpty,
              explanation.caseInsensitiveCompare(hint) != .orderedSame,
              !hint.localizedCaseInsensitiveContains(explanation) else {
            return nil
        }
        return explanation
    }

    static func bannerTooltip(for diagnostic: OperationalDiagnostic) -> String {
        let title = diagnostic.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = []
        if !title.isEmpty { lines.append(title) }
        if !explanation.isEmpty, explanation.caseInsensitiveCompare(title) != .orderedSame {
            lines.append(explanation)
        }
        if !hint.isEmpty, hint.caseInsensitiveCompare(explanation) != .orderedSame, hint.caseInsensitiveCompare(title) != .orderedSame {
            lines.append(hint)
        }
        return lines.joined(separator: "\n")
    }
}

/// Collapsed disclosure for raw Kubernetes/Go error details and supplemental
/// context so operators can expand full technical output on demand without
/// cluttering primary workspace or inspector surfaces.
struct DiagnosticTechnicalDetailsDisclosure: View {
    let summary: String?
    let rawDetail: String
    var label: String = "Technical Details"
    @State private var isExpanded = false

    init(summary: String? = nil, rawDetail: String, label: String = "Technical Details") {
        self.summary = summary
        self.rawDetail = rawDetail
        self.label = label
    }

    init(diagnostic: OperationalDiagnostic, includeExplanation: Bool = true, label: String = "Technical Details") {
        self.summary = includeExplanation ? OperationalDiagnosticPresentation.supplementalExplanation(for: diagnostic) : nil
        self.rawDetail = diagnostic.rawDetail
        self.label = label
    }

    private var trimmedSummary: String {
        summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var trimmedRawDetail: String {
        rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var detailKey: String {
        "\(trimmedSummary)\u{0}\(trimmedRawDetail)"
    }

    var body: some View {
        if !trimmedSummary.isEmpty || !trimmedRawDetail.isEmpty {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if !trimmedSummary.isEmpty {
                        Text(trimmedSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !trimmedRawDetail.isEmpty {
                        Text(trimmedRawDetail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            } label: {
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .onChange(of: detailKey) { _, _ in isExpanded = false }
            .accessibilityIdentifier("diagnostic.technicalDetails")
        }
    }
}

private struct KubeconfigDiagnosticsDisclosure: View {
    let error: String?
    let diagnostics: [KubeconfigDiagnostic]
    @State private var isExpanded = false

    private var trimmedError: String {
        error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var showsStandaloneError: Bool {
        guard !trimmedError.isEmpty else { return false }
        return !diagnostics.contains(where: { $0.message.localizedCaseInsensitiveContains(trimmedError) })
    }

    private var contentKey: String {
        "\(trimmedError)|\(diagnostics.map { "\($0.code):\($0.message)" }.joined(separator: ";"))"
    }

    var body: some View {
        if showsStandaloneError || !diagnostics.isEmpty {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if showsStandaloneError {
                        Text(trimmedError)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    ForEach(diagnostics) { diagnostic in
                        Label {
                            Text(diagnostic.message)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: diagnostic.symbolName)
                                .font(.caption)
                                .foregroundStyle(diagnostic.severity == "error" ? .red : .orange)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            } label: {
                Text("Technical Details")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .onChange(of: contentKey) { _, _ in isExpanded = false }
            .accessibilityIdentifier("onboarding.diagnosticsTechnicalDetails")
        }
    }
}

/// Compact wrapping button-row layout so recovery action bars never clip inside
/// narrow inspectors or compact browser widths.
struct WrappingHStackLayout: Layout {
    enum Alignment: Sendable {
        case leading
        case center
        case trailing
    }

    var alignment: Alignment = .leading
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(proposalWidth: proposal.width, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.enumerated().reduce(CGFloat(0)) { total, item in
            total + item.element.height + (item.offset > 0 ? verticalSpacing : 0)
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(proposalWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x: CGFloat
            switch alignment {
            case .leading:
                x = bounds.minX
            case .center:
                x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            case .trailing:
                x = bounds.maxX - row.width
            }
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(proposalWidth: CGFloat?, subviews: Subviews) -> [Row] {
        let maxWidth: CGFloat = if let width = proposalWidth, width.isFinite {
            max(0, width)
        } else {
            .infinity
        }
        var rows: [Row] = []
        var current = Row()

        for subview in subviews {
            let idealSize = subview.sizeThatFits(.unspecified)
            let effectiveSize: CGSize = if maxWidth.isFinite, idealSize.width > maxWidth {
                subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            } else {
                idealSize
            }
            let neededWidth = current.items.isEmpty ? effectiveSize.width : (current.width + horizontalSpacing + effectiveSize.width)

            if !current.items.isEmpty, neededWidth > maxWidth {
                rows.append(current)
                current = Row()
            }
            if !current.items.isEmpty {
                current.width += horizontalSpacing
            }
            current.items.append(RowItem(subview: subview, size: effectiveSize))
            current.width += effectiveSize.width
            current.height = max(current.height, effectiveSize.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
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
                        .fixedSize(horizontal: false, vertical: true)
                    if !trimmed.isEmpty && !isValid {
                        Text("Namespace names must be lowercase letters, digits, or hyphens (1–63 characters, starting and ending with a letter or digit).")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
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
