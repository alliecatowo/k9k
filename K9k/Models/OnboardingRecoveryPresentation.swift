import Foundation

/// Semantic classification of the first-run onboarding or connection-recovery state.
enum OnboardingStateKind: String, Equatable, Hashable, Sendable {
    case connecting
    case missingDisposableKubeconfig
    case missingKubeconfig
    case emptyKubeconfig
    case malformedKubeconfig
    case blockedByDisposablePolicy
    case invalidContext
    case needsContextSelection
    case authenticationFailed
    case accessDenied
    case helperUnavailable
    case unreachable
    case ready
}

/// Semantic visual tone mapped by SwiftUI views without coupling pure models to SwiftUI.
enum OnboardingStatusTone: String, Equatable, Hashable, Sendable {
    case accent
    case warning
    case danger
    case success
    case neutral
}

/// One-click actions exposed on the onboarding and recovery surface.
enum OnboardingActionKind: String, Equatable, Hashable, Sendable, Identifiable {
    case chooseKubeconfig
    case reloadKubeconfig
    case retryConnection
    case useDefaultKubeconfig
    case manageContexts

    var id: String { rawValue }
}

struct OnboardingActionDescriptor: Equatable, Hashable, Sendable, Identifiable {
    let kind: OnboardingActionKind
    let title: String
    let systemImage: String
    let isProminent: Bool
    let isDisabled: Bool
    let accessibilityIdentifier: String

    var id: OnboardingActionKind { kind }
}

enum OnboardingStepStatus: String, Equatable, Hashable, Sendable {
    case completed
    case active
    case blocked
    case upcoming
}

struct OnboardingHandoffStep: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let number: Int
    let title: String
    let detail: String
    let status: OnboardingStepStatus
}

enum OnboardingHandoffReadiness: Equatable, Hashable, Sendable {
    case needsSetup(reason: String)
    case needsContextSelection(availableContextCount: Int)
    case connecting
    case blocked(reason: String)
    case readyToBrowse(contextName: String, isReadOnly: Bool)

    var isReadyToBrowse: Bool {
        if case .readyToBrowse = self { return true }
        return false
    }
}

struct DisposablePolicySummary: Equatable, Hashable, Sendable {
    let title: String
    let summary: String
    let permittedRules: [String]
    let blocksDefaultFallback: Bool
}

struct RedactedKubeconfigFileMetadata: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let redactedPath: String
    let exists: Bool
    let readable: Bool
    let statusLabel: String
    let redactedError: String?
}

struct RedactedKubeconfigDiagnosticItem: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let code: String
    let severity: String
    let symbolName: String
    let redactedMessage: String
}

struct OnboardingTechnicalDetails: Equatable, Hashable, Sendable {
    let label: String
    let isExpandedByDefault: Bool
    let sourceDisplayName: String
    let contextCount: Int
    let files: [RedactedKubeconfigFileMetadata]
    let standaloneError: String?
    let diagnostics: [RedactedKubeconfigDiagnosticItem]

    var hasContent: Bool {
        !sourceDisplayName.isEmpty
            || !files.isEmpty
            || (standaloneError?.isEmpty == false)
            || !diagnostics.isEmpty
    }

    var contentKey: String {
        let fileKey = files
            .map { "\($0.redactedPath):\($0.exists):\($0.readable):\($0.redactedError ?? "")" }
            .joined(separator: ";")
        let diagKey = diagnostics
            .map { "\($0.code):\($0.redactedMessage)" }
            .joined(separator: ";")
        return "\(sourceDisplayName)|\(contextCount)|\(fileKey)|\(standaloneError ?? "")|\(diagKey)"
    }
}

struct OnboardingDiagnosticsPresentation: Equatable, Hashable, Sendable {
    let sectionTitle: String
    let headlineSummary: String
    let isPolicyBlock: Bool
    let isErrorSeverity: Bool
    let technicalDetails: OnboardingTechnicalDetails
}

struct OnboardingConnectionRecoveryPresentation: Equatable, Hashable, Sendable {
    let sectionTitle: String
    let recoveryHint: String?
    let technicalDetailsLabel: String
    let isExpandedByDefault: Bool
    let redactedRawDetail: String
}

struct OnboardingRecoverySnapshot: Equatable, Hashable, Sendable {
    let connectionState: WorkspaceConnectionState
    let kubeconfigStatus: KubeconfigStatus?
    let contexts: [KubeContext]
    let selectedContext: KubeContext?
    let connectionDiagnostic: OperationalDiagnostic?
    let contextSelectionError: String?
    let explicitKubeconfigPath: String?
    let isDisposableOnly: Bool
    let isReadOnly: Bool
    let isBusy: Bool

    init(
        connectionState: WorkspaceConnectionState,
        kubeconfigStatus: KubeconfigStatus? = nil,
        contexts: [KubeContext] = [],
        selectedContext: KubeContext? = nil,
        connectionDiagnostic: OperationalDiagnostic? = nil,
        contextSelectionError: String? = nil,
        explicitKubeconfigPath: String? = nil,
        isDisposableOnly: Bool = false,
        isReadOnly: Bool = false,
        isBusy: Bool = false
    ) {
        self.connectionState = connectionState
        self.kubeconfigStatus = kubeconfigStatus
        self.contexts = contexts
        self.selectedContext = selectedContext
        self.connectionDiagnostic = connectionDiagnostic
        self.contextSelectionError = contextSelectionError
        self.explicitKubeconfigPath = explicitKubeconfigPath
        self.isDisposableOnly = isDisposableOnly
        self.isReadOnly = isReadOnly
        self.isBusy = isBusy
    }
}

struct OnboardingRecoveryPresentation: Equatable, Hashable, Sendable {
    static let technicalDetailsLabel = "Technical Details"
    static let disposableBannerTitle = "Disposable-Only Session"

    let stateKind: OnboardingStateKind
    let sidebarStatusTitle: String
    let headline: String
    let summary: String
    let symbolName: String
    let tone: OnboardingStatusTone
    let isConnecting: Bool
    let isDisposableOnly: Bool
    let isDisposablePolicyBlocked: Bool
    let isReadOnly: Bool
    let disposablePolicyBanner: DisposablePolicySummary?
    let actions: [OnboardingActionDescriptor]
    let handoffSteps: [OnboardingHandoffStep]
    let handoffReadiness: OnboardingHandoffReadiness
    let contextSelectionError: String?
    let diagnosticsSection: OnboardingDiagnosticsPresentation?
    let connectionRecoverySection: OnboardingConnectionRecoveryPresentation?
    let showsAvailableContexts: Bool
    let showsContextsBeforeDiagnostics: Bool
    let sourceSummaryLine: String?
    let sourceTechnicalDetails: OnboardingTechnicalDetails?

    static func make(
        from snapshot: OnboardingRecoverySnapshot,
        homeDirectories: [String]? = nil
    ) -> OnboardingRecoveryPresentation {
        let policyDiagnostic = snapshot.kubeconfigStatus?.diagnostics.first(where: { $0.code == "disposable_policy_blocked" })
        let isPolicyBlocked = snapshot.connectionState == .invalidContext && policyDiagnostic != nil
        let stateKind = classifyState(snapshot: snapshot, isPolicyBlocked: isPolicyBlocked)

        let headline = makeHeadline(stateKind: stateKind, snapshot: snapshot)
        let summary = makeSummary(stateKind: stateKind, snapshot: snapshot, homeDirectories: homeDirectories)
        let (symbolName, tone) = makeSymbolAndTone(for: stateKind)
        let disposableBanner = snapshot.isDisposableOnly ? makeDisposablePolicySummary() : nil
        let actions = makeActions(stateKind: stateKind, snapshot: snapshot)
        let handoffSteps = makeHandoffSteps(stateKind: stateKind, snapshot: snapshot, homeDirectories: homeDirectories)
        let handoffReadiness = makeHandoffReadiness(stateKind: stateKind, headline: headline, snapshot: snapshot)

        let redactedSelectionError: String? = {
            guard let raw = snapshot.contextSelectionError?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return SensitiveMetadataRedactor.redactText(raw, homeDirectories: homeDirectories)
        }()

        let technicalDetails = makeTechnicalDetails(
            status: snapshot.kubeconfigStatus,
            isDisposableOnly: snapshot.isDisposableOnly,
            headline: headline,
            summary: summary,
            homeDirectories: homeDirectories
        )
        let diagnosticsSection = makeDiagnosticsSection(
            stateKind: stateKind,
            status: snapshot.kubeconfigStatus,
            policyDiagnostic: policyDiagnostic,
            technicalDetails: technicalDetails,
            homeDirectories: homeDirectories
        )
        let connectionRecoverySection = makeConnectionRecoverySection(
            diagnostic: snapshot.connectionDiagnostic,
            homeDirectories: homeDirectories
        )

        let sourceSummaryLine = makeSourceSummaryLine(
            status: snapshot.kubeconfigStatus,
            isDisposableOnly: snapshot.isDisposableOnly,
            contextCount: snapshot.contexts.count,
            homeDirectories: homeDirectories
        )

        let sourceTechnicalDetails: OnboardingTechnicalDetails? =
            (diagnosticsSection == nil && connectionRecoverySection == nil && technicalDetails.hasContent)
            ? technicalDetails
            : nil

        return OnboardingRecoveryPresentation(
            stateKind: stateKind,
            sidebarStatusTitle: snapshot.connectionState.sidebarStatusTitle,
            headline: headline,
            summary: summary,
            symbolName: symbolName,
            tone: tone,
            isConnecting: stateKind == .connecting,
            isDisposableOnly: snapshot.isDisposableOnly,
            isDisposablePolicyBlocked: isPolicyBlocked,
            isReadOnly: snapshot.isReadOnly,
            disposablePolicyBanner: disposableBanner,
            actions: actions,
            handoffSteps: handoffSteps,
            handoffReadiness: handoffReadiness,
            contextSelectionError: redactedSelectionError,
            diagnosticsSection: diagnosticsSection,
            connectionRecoverySection: connectionRecoverySection,
            showsAvailableContexts: !snapshot.contexts.isEmpty && stateKind != .ready,
            showsContextsBeforeDiagnostics: stateKind == .needsContextSelection,
            sourceSummaryLine: sourceSummaryLine,
            sourceTechnicalDetails: sourceTechnicalDetails
        )
    }

    private static func classifyState(
        snapshot: OnboardingRecoverySnapshot,
        isPolicyBlocked: Bool
    ) -> OnboardingStateKind {
        switch snapshot.connectionState {
        case .connecting:
            return .connecting
        case .ready:
            return .ready
        case .needsKubeconfig:
            if snapshot.kubeconfigStatus?.state == "empty" {
                return .emptyKubeconfig
            }
            if snapshot.isDisposableOnly {
                let isUnconfiguredDisposable = snapshot.kubeconfigStatus == nil
                    || snapshot.kubeconfigStatus?.source == "disposable"
                    || (snapshot.kubeconfigStatus?.paths.isEmpty == true)
                if isUnconfiguredDisposable {
                    return .missingDisposableKubeconfig
                }
            }
            return .missingKubeconfig
        case .invalidKubeconfig:
            return .malformedKubeconfig
        case .needsContextSelection:
            return .needsContextSelection
        case .invalidContext:
            return isPolicyBlocked ? .blockedByDisposablePolicy : .invalidContext
        case .authenticationFailed:
            return .authenticationFailed
        case .accessDenied:
            return .accessDenied
        case .unreachable:
            if let cat = snapshot.connectionDiagnostic?.category,
               cat == .helperMissing || cat == .helperExited || cat == .protocolError {
                return .helperUnavailable
            }
            return .unreachable
        }
    }

    private static func makeHeadline(
        stateKind: OnboardingStateKind,
        snapshot: OnboardingRecoverySnapshot
    ) -> String {
        switch stateKind {
        case .connecting: "Connecting to Kubernetes…"
        case .missingDisposableKubeconfig, .missingKubeconfig: "Connect a Kubernetes Cluster"
        case .emptyKubeconfig: "No Contexts in Kubeconfig"
        case .malformedKubeconfig: "Kubeconfig Could Not Be Loaded"
        case .needsContextSelection: "Select a Kubernetes Context"
        case .blockedByDisposablePolicy: "Context Blocked by Disposable-Only Policy"
        case .invalidContext: "Current Kubeconfig Context Is Invalid"
        case .authenticationFailed: snapshot.connectionDiagnostic?.title ?? "Authentication Failed"
        case .accessDenied: snapshot.connectionDiagnostic?.title ?? "Cluster Access Denied"
        case .helperUnavailable: snapshot.connectionDiagnostic?.title ?? "Kubernetes Helper Unavailable"
        case .unreachable: snapshot.connectionDiagnostic?.title ?? "Cluster Unreachable"
        case .ready: "Connected"
        }
    }

    private static func makeSummary(
        stateKind: OnboardingStateKind,
        snapshot: OnboardingRecoverySnapshot,
        homeDirectories: [String]?
    ) -> String {
        switch stateKind {
        case .connecting:
            return "Inspecting kubeconfig and checking Kubernetes API discovery."
        case .missingDisposableKubeconfig:
            return "Choose an explicit disposable kubeconfig file outside ~/.kube pointing to a loopback HTTPS cluster (127.0.0.1 or [::1]), or reload once one is configured."
        case .missingKubeconfig:
            if snapshot.isDisposableOnly {
                return "The selected disposable kubeconfig file was not found. Choose an explicit loopback HTTPS fixture outside ~/.kube (127.0.0.1 or [::1]), or restore the file and reload."
            }
            return "K9k did not find a kubeconfig file at the configured location. Choose an existing kubeconfig file or create one (for example with kind, minikube, or your cloud CLI) and reload."
        case .emptyKubeconfig:
            return "K9k loaded your kubeconfig file, but it does not define any contexts yet. Add a cluster context or choose another kubeconfig file."
        case .malformedKubeconfig:
            return "K9k could not read or parse the configured kubeconfig file. Choose another file or inspect technical details below."
        case .needsContextSelection:
            let count = snapshot.contexts.count
            return "Your kubeconfig defines \(count) context\(count == 1 ? "" : "s"), but no current-context is selected. Choose one below to connect."
        case .blockedByDisposablePolicy:
            return "Disposable-only mode only connects to explicit loopback HTTPS clusters (127.0.0.1 or [::1]) without proxies, exec authentication, or external credential files."
        case .invalidContext:
            return "The kubeconfig current-context cannot be loaded. Pick a working context below or inspect context references."
        case .helperUnavailable:
            let raw = snapshot.connectionDiagnostic?.explanation ?? "K9k’s Kubernetes helper could not be started or exited unexpectedly."
            return SensitiveMetadataRedactor.redactText(raw, homeDirectories: homeDirectories)
        case .authenticationFailed, .accessDenied, .unreachable:
            let raw = snapshot.connectionDiagnostic?.explanation ?? "K9k could not reach the Kubernetes API server for the selected context."
            return SensitiveMetadataRedactor.redactText(raw, homeDirectories: homeDirectories)
        case .ready:
            if let name = snapshot.selectedContext?.name, !name.isEmpty {
                return snapshot.isReadOnly
                    ? "Connected to “\(name)” in Read-only Mode."
                    : "Connected to “\(name)”."
            }
            return ""
        }
    }

    private static func makeSymbolAndTone(for stateKind: OnboardingStateKind) -> (String, OnboardingStatusTone) {
        switch stateKind {
        case .connecting: ("arrow.triangle.2.circlepath", .accent)
        case .missingDisposableKubeconfig, .missingKubeconfig, .emptyKubeconfig: ("doc.badge.gearshape", .accent)
        case .malformedKubeconfig, .blockedByDisposablePolicy, .invalidContext: ("exclamationmark.triangle.fill", .warning)
        case .needsContextSelection: ("server.rack", .accent)
        case .authenticationFailed: ("key.slash", .warning)
        case .accessDenied: ("hand.raised.fill", .warning)
        case .helperUnavailable: ("wrench.and.screwdriver.fill", .danger)
        case .unreachable: ("wifi.exclamationmark", .danger)
        case .ready: ("checkmark.shield", .success)
        }
    }

    private static func makeDisposablePolicySummary() -> DisposablePolicySummary {
        DisposablePolicySummary(
            title: disposableBannerTitle,
            summary: "Personal preferences and ~/.kube/config are isolated and never read or modified. Default kubeconfig fallback is disabled.",
            permittedRules: [
                "Permitted: an explicit loopback HTTPS disposable fixture (127.0.0.1 or [::1]) stored outside ~/.kube.",
                "Blocked: remote clusters, exec or auth-provider plugins, proxy-url overrides, impersonation, and external credential files.",
            ],
            blocksDefaultFallback: true
        )
    }

    private static func makeActions(
        stateKind: OnboardingStateKind,
        snapshot: OnboardingRecoverySnapshot
    ) -> [OnboardingActionDescriptor] {
        let disabled = snapshot.isBusy || stateKind == .connecting
        let isRetryState = stateKind == .unreachable || stateKind == .authenticationFailed || stateKind == .accessDenied || stateKind == .helperUnavailable
        let chooseIsProminent = stateKind == .missingDisposableKubeconfig
            || stateKind == .missingKubeconfig
            || stateKind == .emptyKubeconfig
            || stateKind == .malformedKubeconfig
            || stateKind == .blockedByDisposablePolicy
        let reloadIsProminent = isRetryState

        let reloadAction = OnboardingActionDescriptor(
            kind: isRetryState ? .retryConnection : .reloadKubeconfig,
            title: isRetryState ? "Retry Connection" : "Reload Kubeconfig",
            systemImage: "arrow.clockwise",
            isProminent: reloadIsProminent,
            isDisabled: disabled,
            accessibilityIdentifier: "onboarding.reloadButton"
        )
        let chooseAction = OnboardingActionDescriptor(
            kind: .chooseKubeconfig,
            title: "Choose Kubeconfig…",
            systemImage: "folder",
            isProminent: chooseIsProminent,
            isDisabled: disabled,
            accessibilityIdentifier: "onboarding.chooseKubeconfigButton"
        )

        var actions: [OnboardingActionDescriptor] = chooseIsProminent
            ? [chooseAction, reloadAction]
            : [reloadAction, chooseAction]

        let hasExplicitPath = snapshot.explicitKubeconfigPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if !snapshot.isDisposableOnly && hasExplicitPath {
            actions.append(OnboardingActionDescriptor(
                kind: .useDefaultKubeconfig,
                title: "Use Default Kubeconfig",
                systemImage: "arrow.uturn.backward",
                isProminent: false,
                isDisabled: disabled,
                accessibilityIdentifier: "onboarding.useDefaultButton"
            ))
        }

        if !snapshot.contexts.isEmpty {
            actions.append(OnboardingActionDescriptor(
                kind: .manageContexts,
                title: "Manage Contexts…",
                systemImage: "server.rack",
                isProminent: false,
                isDisabled: disabled,
                accessibilityIdentifier: "onboarding.manageContextsButton"
            ))
        }

        return actions
    }

    private static func makeHandoffSteps(
        stateKind: OnboardingStateKind,
        snapshot: OnboardingRecoverySnapshot,
        homeDirectories: [String]?
    ) -> [OnboardingHandoffStep] {
        let step1Title = snapshot.isDisposableOnly ? "Choose Disposable Fixture" : "Choose Kubeconfig"
        let step2Title = "Verify Context"
        let step3Title = snapshot.isReadOnly ? "Browse Read-Only" : "Browse Cluster"

        let step3DefaultDetail = snapshot.isReadOnly
            ? "Inspect workloads, logs, and RBAC safely while mutations stay blocked."
            : "Inspect workloads, logs, and RBAC once Kubernetes API discovery completes."
        let step2DefaultDetail = snapshot.isDisposableOnly
            ? "Confirm context references resolve and target a permitted loopback HTTPS cluster."
            : "Confirm cluster and user references resolve, then select a context to connect."

        let contextCount = snapshot.contexts.count
        let loadedContextsDetail = contextCount > 0
            ? "Loaded kubeconfig with \(contextCount) context\(contextCount == 1 ? "" : "s")."
            : "Kubeconfig loaded."

        let step1: OnboardingHandoffStep
        let step2: OnboardingHandoffStep
        let step3: OnboardingHandoffStep

        switch stateKind {
        case .missingDisposableKubeconfig:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: "Select an explicit loopback HTTPS fixture outside ~/.kube (⇧⌘O).", status: .active)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .missingKubeconfig:
            let explicitMissing = snapshot.kubeconfigStatus?.source == "explicit" || snapshot.kubeconfigStatus?.source == "env"
            step1 = OnboardingHandoffStep(
                id: "choose", number: 1, title: step1Title,
                detail: explicitMissing
                    ? "Configured file was not found. Choose another kubeconfig file or restore it and reload."
                    : "Choose a kubeconfig file (⇧⌘O) or create ~/.kube/config and reload.",
                status: explicitMissing ? .blocked : .active
            )
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .emptyKubeconfig:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: "Loaded kubeconfig defines 0 contexts. Choose another file or add a context and reload.", status: .blocked)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .malformedKubeconfig:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: "Kubeconfig could not be read or parsed. Choose a valid file or inspect Technical Details.", status: .blocked)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .blockedByDisposablePolicy:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: "Blocked by disposable-only policy. Choose a loopback fixture or switch to a permitted context.", status: .blocked)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .invalidContext:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: "Current context references are invalid. Inspect references or connect to a working context below.", status: .blocked)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .needsContextSelection:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: "Pick one of the available contexts below or open Manage Contexts… (⇧⌘C).", status: .active)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .connecting:
            let hasConfig = snapshot.kubeconfigStatus != nil
            let contextDetail: String
            if let name = snapshot.selectedContext?.name, !name.isEmpty {
                contextDetail = "Selected context “\(name)”."
            } else {
                contextDetail = "Resolving active kubeconfig context…"
            }
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: hasConfig ? loadedContextsDetail : "Inspecting configured kubeconfig source…", status: hasConfig ? .completed : .active)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: contextDetail, status: snapshot.selectedContext != nil ? .completed : .active)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: "Checking Kubernetes API discovery…", status: .active)

        case .helperUnavailable, .authenticationFailed, .accessDenied, .unreachable:
            let selectedLabel = snapshot.selectedContext.map { "Selected context “\($0.name)”." } ?? "Context selected."
            let failureDetail = snapshot.connectionDiagnostic.map {
                let hint = $0.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
                let chosen = hint.isEmpty ? $0.explanation : hint
                return SensitiveMetadataRedactor.redactText(chosen, homeDirectories: homeDirectories)
            } ?? "Retry the connection, switch contexts, or choose another kubeconfig."
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: selectedLabel, status: .completed)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: failureDetail, status: .blocked)

        case .ready:
            let selectedLabel = snapshot.selectedContext.map { "Connected to context “\($0.name)”." } ?? "Context verified."
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: selectedLabel, status: .completed)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .completed)
        }

        return [step1, step2, step3]
    }

    private static func makeHandoffReadiness(
        stateKind: OnboardingStateKind,
        headline: String,
        snapshot: OnboardingRecoverySnapshot
    ) -> OnboardingHandoffReadiness {
        switch stateKind {
        case .missingDisposableKubeconfig:
            return .needsSetup(reason: "Choose a disposable loopback kubeconfig file outside ~/.kube.")
        case .missingKubeconfig:
            return .needsSetup(reason: "Configured kubeconfig file was not found.")
        case .emptyKubeconfig:
            return .needsSetup(reason: "Loaded kubeconfig defines no contexts.")
        case .needsContextSelection:
            return .needsContextSelection(availableContextCount: snapshot.contexts.count)
        case .connecting:
            return .connecting
        case .malformedKubeconfig:
            return .blocked(reason: "Kubeconfig could not be read or parsed.")
        case .blockedByDisposablePolicy:
            return .blocked(reason: "Current context is blocked by disposable-only policy.")
        case .invalidContext:
            return .blocked(reason: "Current kubeconfig context has invalid references.")
        case .helperUnavailable, .authenticationFailed, .accessDenied, .unreachable:
            return .blocked(reason: headline)
        case .ready:
            let active = snapshot.selectedContext?.name ?? snapshot.kubeconfigStatus?.activeContext ?? ""
            return .readyToBrowse(contextName: active, isReadOnly: snapshot.isReadOnly)
        }
    }

    private static func makeTechnicalDetails(
        status: KubeconfigStatus?,
        isDisposableOnly: Bool,
        headline: String,
        summary: String,
        homeDirectories: [String]?
    ) -> OnboardingTechnicalDetails {
        let sourceDisplayName = status?.sourceDisplayName
            ?? (isDisposableOnly ? "Disposable-only session" : "Default (~/.kube/config)")
        let contextCount = status?.contextCount ?? 0

        let files: [RedactedKubeconfigFileMetadata] = (status?.paths ?? []).enumerated().map { index, file in
            let redactedPath = SensitiveMetadataRedactor.redactPath(file.path, homeDirectories: homeDirectories)
            let redactedError: String? = {
                guard let raw = file.error?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
                return SensitiveMetadataRedactor.redactText(raw, homeDirectories: homeDirectories)
            }()
            let statusLabel: String
            if let redactedError, !redactedError.isEmpty {
                statusLabel = "Unreadable"
            } else if file.exists && file.readable {
                statusLabel = "Readable"
            } else if file.exists {
                statusLabel = "Not readable"
            } else {
                statusLabel = "Not found"
            }
            return RedactedKubeconfigFileMetadata(
                id: "\(index)-\(redactedPath)",
                redactedPath: redactedPath,
                exists: file.exists,
                readable: file.readable,
                statusLabel: statusLabel,
                redactedError: redactedError
            )
        }

        let diagnostics: [RedactedKubeconfigDiagnosticItem] = (status?.diagnostics ?? []).enumerated().map { index, diagnostic in
            RedactedKubeconfigDiagnosticItem(
                id: "\(index)-\(diagnostic.code)",
                code: diagnostic.code,
                severity: diagnostic.severity,
                symbolName: diagnostic.symbolName,
                redactedMessage: SensitiveMetadataRedactor.redactText(diagnostic.message, homeDirectories: homeDirectories)
            )
        }

        let standaloneError: String? = {
            guard let raw = status?.error?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            let redacted = SensitiveMetadataRedactor.redactText(raw, homeDirectories: homeDirectories)
            guard redacted.caseInsensitiveCompare(headline) != .orderedSame,
                  redacted.caseInsensitiveCompare(summary) != .orderedSame,
                  !diagnostics.contains(where: { $0.redactedMessage.localizedCaseInsensitiveContains(redacted) }) else {
                return nil
            }
            return redacted
        }()

        return OnboardingTechnicalDetails(
            label: technicalDetailsLabel,
            isExpandedByDefault: false,
            sourceDisplayName: sourceDisplayName,
            contextCount: contextCount,
            files: files,
            standaloneError: standaloneError,
            diagnostics: diagnostics
        )
    }

    private static func makeDiagnosticsSection(
        stateKind: OnboardingStateKind,
        status: KubeconfigStatus?,
        policyDiagnostic: KubeconfigDiagnostic?,
        technicalDetails: OnboardingTechnicalDetails,
        homeDirectories: [String]?
    ) -> OnboardingDiagnosticsPresentation? {
        guard let status else { return nil }

        let shouldShow: Bool
        switch stateKind {
        case .malformedKubeconfig, .blockedByDisposablePolicy, .invalidContext, .emptyKubeconfig:
            shouldShow = !status.diagnostics.isEmpty
                || !(status.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || !status.paths.isEmpty
        case .missingDisposableKubeconfig:
            shouldShow = false
        case .missingKubeconfig:
            shouldShow = status.source == "explicit" || status.source == "env"
        default:
            let actionable = status.diagnostics.filter {
                $0.code != "disposable_kubeconfig_required" && $0.code != "current_context_unset"
            }
            shouldShow = !actionable.isEmpty
        }

        guard shouldShow else { return nil }

        if stateKind == .blockedByDisposablePolicy, let blocked = policyDiagnostic {
            let redactedReason = SensitiveMetadataRedactor.redactText(blocked.message, homeDirectories: homeDirectories)
            return OnboardingDiagnosticsPresentation(
                sectionTitle: "Diagnostics",
                headlineSummary: redactedReason,
                isPolicyBlock: true,
                isErrorSeverity: true,
                technicalDetails: technicalDetails
            )
        }

        let count = status.diagnostics.count
        let isErrorSeverity = status.diagnostics.contains(where: { $0.severity == "error" })
        let summaryText: String
        switch stateKind {
        case .emptyKubeconfig:
            summaryText = "Loaded kubeconfig defines no contexts. Expand \(technicalDetailsLabel) to inspect redacted file metadata."
        case .missingKubeconfig:
            summaryText = "The configured kubeconfig file was not found. Expand \(technicalDetailsLabel) to inspect redacted path status."
        default:
            summaryText = count > 0
                ? "\(count) kubeconfig \(count == 1 ? "issue" : "issues") reported. Expand \(technicalDetailsLabel) to inspect redacted parser and reference metadata."
                : "Kubeconfig validation reported an error. Expand \(technicalDetailsLabel) to inspect redacted metadata."
        }

        return OnboardingDiagnosticsPresentation(
            sectionTitle: "Diagnostics",
            headlineSummary: summaryText,
            isPolicyBlock: false,
            isErrorSeverity: isErrorSeverity,
            technicalDetails: technicalDetails
        )
    }

    private static func makeConnectionRecoverySection(
        diagnostic: OperationalDiagnostic?,
        homeDirectories: [String]?
    ) -> OnboardingConnectionRecoveryPresentation? {
        guard let diagnostic else { return nil }
        let hint = diagnostic.recoveryHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = diagnostic.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        let distinctHint: String? = (!hint.isEmpty && hint.caseInsensitiveCompare(explanation) != .orderedSame)
            ? SensitiveMetadataRedactor.redactText(hint, homeDirectories: homeDirectories)
            : nil
        let rawDetail = diagnostic.rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        let redactedRaw = rawDetail.isEmpty ? "" : SensitiveMetadataRedactor.redactText(rawDetail, homeDirectories: homeDirectories)
        guard distinctHint != nil || !redactedRaw.isEmpty else { return nil }

        return OnboardingConnectionRecoveryPresentation(
            sectionTitle: "Recovery Details",
            recoveryHint: distinctHint,
            technicalDetailsLabel: technicalDetailsLabel,
            isExpandedByDefault: false,
            redactedRawDetail: redactedRaw
        )
    }

    private static func makeSourceSummaryLine(
        status: KubeconfigStatus?,
        isDisposableOnly: Bool,
        contextCount: Int,
        homeDirectories: [String]?
    ) -> String? {
        guard let status else {
            return isDisposableOnly ? "Source: Disposable-only session · No file selected" : nil
        }

        var parts = ["Source: \(status.sourceDisplayName)"]
        if status.paths.isEmpty {
            if status.source == "disposable" {
                parts.append("No file selected")
            }
        } else if status.paths.count == 1, let file = status.paths.first {
            let redactedPath = SensitiveMetadataRedactor.redactPath(file.path, homeDirectories: homeDirectories)
            let safeName: String
            if redactedPath == "~" || redactedPath.isEmpty {
                safeName = redactedPath.isEmpty ? "kubeconfig" : redactedPath
            } else {
                let basename = URL(fileURLWithPath: redactedPath).lastPathComponent
                safeName = basename.isEmpty ? redactedPath : basename
            }
            if !file.exists {
                parts.append("\(safeName) (not found)")
            } else if !file.readable {
                parts.append("\(safeName) (unreadable)")
            } else {
                parts.append(safeName)
            }
        } else {
            parts.append("\(status.paths.count) files")
        }

        let effectiveCount = max(contextCount, status.contextCount)
        if effectiveCount > 0 {
            parts.append("\(effectiveCount) context\(effectiveCount == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }
}
