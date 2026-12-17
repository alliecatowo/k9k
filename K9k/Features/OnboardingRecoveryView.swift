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

    private var presentation: OnboardingRecoveryPresentation {
        OnboardingRecoveryPresentation.make(
            from: OnboardingRecoverySnapshot(
                connectionState: store.connectionState,
                kubeconfigStatus: store.kubeconfigStatus,
                contexts: store.contexts,
                selectedContext: store.selectedContext,
                connectionDiagnostic: store.connectionDiagnostic,
                contextSelectionError: store.contextSelectionError,
                explicitKubeconfigPath: store.explicitKubeconfigPath,
                isDisposableOnly: store.isDisposableOnly,
                isReadOnly: store.isReadOnly,
                isBusy: store.isLoading || store.isSelectingContext
            )
        )
    }

    var body: some View {
        let model = presentation
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection(model)
                if let banner = model.disposablePolicyBanner {
                    disposableSessionBanner(banner)
                }
                actionButtons(model.actions)
                if let selectionError = model.contextSelectionError {
                    contextSelectionErrorSection(selectionError)
                }
                handoffStepsSection(model.handoffSteps)
                if model.showsContextsBeforeDiagnostics && model.showsAvailableContexts {
                    availableContextsSection(model)
                }
                if let diagnostics = model.diagnosticsSection {
                    diagnosticsSection(diagnostics)
                }
                if let recovery = model.connectionRecoverySection {
                    connectionDiagnosticSection(recovery)
                }
                if !model.showsContextsBeforeDiagnostics && model.showsAvailableContexts {
                    availableContextsSection(model)
                }
                if let sourceLine = model.sourceSummaryLine {
                    sourceFooterSection(sourceLine: sourceLine, technicalDetails: model.sourceTechnicalDetails)
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(WindowBackgroundShapeStyle.windowBackground)
        .navigationTitle(model.headline)
    }

    private func color(for tone: OnboardingStatusTone) -> Color {
        switch tone {
        case .accent: .accentColor
        case .warning: .orange
        case .danger: .red
        case .success: .green
        case .neutral: .secondary
        }
    }

    private func headerSection(_ model: OnboardingRecoveryPresentation) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if model.isConnecting {
                ProgressView()
                    .controlSize(.regular)
                    .frame(width: 28, height: 28)
            } else {
                Image(systemName: model.symbolName)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(color(for: model.tone))
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(model.headline)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if model.isReadOnly {
                        Label("Read-Only", systemImage: "lock.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .fixedSize()
                    }
                }
                Text(model.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func disposableSessionBanner(_ banner: DisposablePolicySummary) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(banner.title)
                    .font(.callout.weight(.semibold))
                Text(banner.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(banner.permittedRules, id: \.self) { rule in
                    Text("• \(rule)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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

    private func actionButtons(_ actions: [OnboardingActionDescriptor]) -> some View {
        WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach(actions) { action in
                onboardingActionButton(action)
            }
        }
    }

    @ViewBuilder
    private func onboardingActionButton(_ action: OnboardingActionDescriptor) -> some View {
        if action.isProminent {
            Button {
                perform(action.kind)
            } label: {
                Label(action.title, systemImage: action.systemImage)
            }
            .buttonStyle(.borderedProminent)
            .disabled(action.isDisabled)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        } else {
            Button {
                perform(action.kind)
            } label: {
                Label(action.title, systemImage: action.systemImage)
            }
            .disabled(action.isDisabled)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        }
    }

    private func perform(_ action: OnboardingActionKind) {
        switch action {
        case .chooseKubeconfig:
            if let path = KubeconfigFilePicker.chooseFile() {
                Task { await store.reloadKubeconfig(path: path) }
            }
        case .reloadKubeconfig, .retryConnection:
            Task { await store.reloadKubeconfig() }
        case .useDefaultKubeconfig:
            guard !store.isDisposableOnly else { return }
            Task { await store.reloadKubeconfig(useDefault: true) }
        case .manageContexts:
            openContextManager()
        }
    }

    private func handoffStepsSection(_ steps: [OnboardingHandoffStep]) -> some View {
        GroupBox("Setup Steps") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: stepSymbol(for: step))
                            .font(.callout)
                            .foregroundStyle(stepColor(for: step.status))
                            .frame(width: 18, height: 18)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.title)
                                .font(.callout.weight(step.status == .active || step.status == .blocked ? .semibold : .medium))
                                .foregroundStyle(step.status == .upcoming ? .secondary : .primary)
                            Text(step.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Step \(step.number): \(step.title), \(stepStatusLabel(for: step.status)). \(step.detail)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("onboarding.setupSteps")
    }

    private func stepSymbol(for step: OnboardingHandoffStep) -> String {
        switch step.status {
        case .completed: "checkmark.circle.fill"
        case .active: "\(step.number).circle.fill"
        case .blocked: "exclamationmark.circle.fill"
        case .upcoming: "\(step.number).circle"
        }
    }

    private func stepColor(for status: OnboardingStepStatus) -> Color {
        switch status {
        case .completed: .green
        case .active: .accentColor
        case .blocked: .orange
        case .upcoming: .secondary
        }
    }

    private func stepStatusLabel(for status: OnboardingStepStatus) -> String {
        switch status {
        case .completed: "completed"
        case .active: "current step"
        case .blocked: "needs attention"
        case .upcoming: "upcoming"
        }
    }

    private func diagnosticsSection(_ diagnostics: OnboardingDiagnosticsPresentation) -> some View {
        GroupBox(diagnostics.sectionTitle) {
            VStack(alignment: .leading, spacing: 8) {
                if diagnostics.isPolicyBlock {
                    Label {
                        Text(diagnostics.headlineSummary)
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "shield.slash.fill")
                            .foregroundStyle(.orange)
                    }
                } else {
                    Label {
                        Text(diagnostics.headlineSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: diagnostics.isErrorSeverity ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                            .foregroundStyle(diagnostics.isErrorSeverity ? .red : .orange)
                    }
                }
                OnboardingTechnicalDetailsDisclosure(details: diagnostics.technicalDetails)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private func connectionDiagnosticSection(_ recovery: OnboardingConnectionRecoveryPresentation) -> some View {
        GroupBox(recovery.sectionTitle) {
            VStack(alignment: .leading, spacing: 6) {
                if let hint = recovery.recoveryHint {
                    Text(hint)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DiagnosticTechnicalDetailsDisclosure(
                    summary: nil,
                    rawDetail: recovery.redactedRawDetail,
                    label: recovery.technicalDetailsLabel
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private func availableContextsSection(_ model: OnboardingRecoveryPresentation) -> some View {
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
                                    Text(model.isDisposablePolicyBlocked ? "Blocked" : "Invalid Current")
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

    @ViewBuilder
    private func sourceFooterSection(sourceLine: String, technicalDetails: OnboardingTechnicalDetails?) -> some View {
        if let technicalDetails {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text(sourceLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.sourceSummary")
                    OnboardingTechnicalDetailsDisclosure(details: technicalDetails)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
        } else {
            Label(sourceLine, systemImage: "doc.text")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("onboarding.sourceSummary")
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
        let raw = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "" : SensitiveMetadataRedactor.redactText(raw)
    }

    private var trimmedRawDetail: String {
        let raw = rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "" : SensitiveMetadataRedactor.redactText(raw)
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

private struct OnboardingTechnicalDetailsDisclosure: View {
    let details: OnboardingTechnicalDetails
    @State private var isExpanded: Bool

    init(details: OnboardingTechnicalDetails) {
        self.details = details
        self._isExpanded = State(initialValue: details.isExpandedByDefault)
    }

    var body: some View {
        if details.hasContent {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Source: \(details.sourceDisplayName) · Contexts: \(details.contextCount)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if details.files.isEmpty {
                            Text("Kubeconfig files: none configured")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ForEach(details.files) { file in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Image(systemName: file.exists && file.readable ? "checkmark.circle.fill" : (file.exists ? "exclamationmark.triangle.fill" : "xmark.circle"))
                                        .font(.caption2)
                                        .foregroundStyle(file.exists && file.readable ? .green : (file.exists ? .orange : .secondary))
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(file.redactedPath) (\(file.statusLabel))")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let error = file.redactedError, !error.isEmpty {
                                            Text(error)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.red)
                                                .textSelection(.enabled)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if let standaloneError = details.standaloneError, !standaloneError.isEmpty {
                        Text(standaloneError)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

                    ForEach(details.diagnostics) { diagnostic in
                        Label {
                            Text(diagnostic.redactedMessage)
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

                    Text("Home directory paths and credential material are redacted from technical details.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            } label: {
                Text(details.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .onChange(of: details.contentKey) { _, _ in
                isExpanded = details.isExpandedByDefault
            }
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
