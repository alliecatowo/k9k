import SwiftUI

/// A native counterpart to `kubectl auth can-i`. It intentionally performs a
/// SelfSubjectAccessReview through the selected kubeconfig context rather than
/// trying to infer effective rights from Role and RoleBinding objects.
struct AccessCheckView: View {
    private static let maxQuickScopeNamespaces = 12
    private static let subresourcePresets = [
        "log", "exec", "attach", "portforward", "scale", "status", "ephemeralcontainers", "eviction",
    ]
    private static let knownClusterScopedResources: Set<String> = [
        "namespaces", "nodes", "persistentvolumes", "storageclasses",
        "clusterroles", "clusterrolebindings", "customresourcedefinitions",
        "priorityclasses", "ingressclasses", "csidrivers", "csinodes",
        "runtimeclasses", "validatingwebhookconfigurations", "mutatingwebhookconfigurations",
        "apiservices", "volumeattachments", "flowschemas", "prioritylevelconfigurations",
    ]

    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let initialType: ResourceType?
    let initialResource: ResourceSummary?
    let prefill: AccessCheckPrefill?

    @State private var typeID: String
    @State private var verb: String
    @State private var namespace: String
    @State private var name: String
    @State private var subresource: String
    @State private var review: AccessReview?
    @State private var checkedTarget: AccessCheckTarget?
    @State private var checkErrorCategory: CoreErrorCategory?
    @State private var checkError: String?
    @State private var isChecking = false
    @State private var checkTask: Task<Void, Never>?

    init(initialType: ResourceType?, initialResource: ResourceSummary?, prefill: AccessCheckPrefill? = nil) {
        self.initialType = initialType
        self.initialResource = initialResource
        self.prefill = prefill
        if let prefill, let synthetic = Self.resourceType(fromGVR: prefill.gvr, explicitNamespace: prefill.namespace) {
            _typeID = State(initialValue: synthetic.id)
            _verb = State(initialValue: prefill.verb)
            _namespace = State(initialValue: prefill.namespace)
            _name = State(initialValue: prefill.name)
            _subresource = State(initialValue: prefill.subresource)
        } else {
            _typeID = State(initialValue: initialType?.id ?? "")
            _verb = State(initialValue: "get")
            _namespace = State(initialValue: initialResource?.namespace ?? "")
            _name = State(initialValue: initialResource?.name ?? "")
            _subresource = State(initialValue: "")
        }
    }

    private var availableTypes: [ResourceType] {
        var types = store.discoveredResources
        if let prefill,
           let synthetic = Self.resourceType(fromGVR: prefill.gvr, explicitNamespace: prefill.namespace),
           !types.contains(where: { $0.gvr.caseInsensitiveCompare(synthetic.gvr) == .orderedSame }) {
            types.append(synthetic)
        }
        return types.sorted { $0.kind.localizedStandardCompare($1.kind) == .orderedAscending }
    }

    private var selectedType: ResourceType? {
        availableTypes.first(where: { $0.id == typeID })
    }

    private var currentTarget: AccessCheckTarget? {
        guard let selectedType else { return nil }
        return AccessCheckTarget(
            verb: verb,
            type: selectedType,
            namespace: namespace,
            name: name,
            subresource: subresource
        )
    }

    private var hasStaleResult: Bool {
        guard let checkedTarget, let currentTarget else { return false }
        return checkedTarget != currentTarget && (review != nil || checkError != nil)
    }

    private var assessment: AccessReviewAssessment? {
        if isChecking { return nil }
        if let checkError, !hasStaleResult {
            return AccessReviewAssessment.failure(
                category: checkErrorCategory ?? .unknown,
                message: checkError,
                target: checkedTarget ?? currentTarget
            )
        }
        if let review, let checkedTarget, !hasStaleResult {
            return AccessReviewAssessment.evaluate(
                review: review,
                target: checkedTarget,
                suggestedNamespace: store.suggestedRecoveryNamespace
            )
        }
        if let currentTarget {
            return AccessReviewAssessment.unverifiedPending(
                target: currentTarget,
                inputsChangedAfterPreviousCheck: hasStaleResult
            )
        }
        return nil
    }

    private var trimmedNamespace: String {
        namespace.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasInvalidNamespaceInput: Bool {
        selectedType?.namespaced == true
            && !trimmedNamespace.isEmpty
            && !NamespaceValidator.isValidDNS1123Label(trimmedNamespace)
    }

    private var canSubmitCheck: Bool {
        selectedType != nil
            && !isChecking
            && store.connectionState == .ready
            && !hasInvalidNamespaceInput
    }

    private var allQuickScopeNamespaces: [String] {
        var candidates = Set(store.namespaces.filter { $0 != NamespaceSelection.all && !$0.isEmpty })
        if let ctxNS = store.selectedContext?.namespace?.trimmingCharacters(in: .whitespacesAndNewlines), !ctxNS.isEmpty {
            candidates.insert(ctxNS)
        }
        if let suggested = store.suggestedRecoveryNamespace?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty, suggested != NamespaceSelection.all {
            candidates.insert(suggested)
        }
        return candidates.sorted()
    }

    private var quickScopeNamespaces: [String] {
        Array(allQuickScopeNamespaces.prefix(Self.maxQuickScopeNamespaces))
    }

    private static func resourceType(fromGVR gvr: String, explicitNamespace: String) -> ResourceType? {
        let parts = gvr.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        switch parts.count {
        case 2:
            let namespaced = !explicitNamespace.isEmpty || !knownClusterScopedResources.contains(parts[1].lowercased())
            return ResourceType(group: "", version: parts[0], resource: parts[1], kind: parts[1].capitalized, namespaced: namespaced, shortNames: [])
        case 3:
            let namespaced = !explicitNamespace.isEmpty || !knownClusterScopedResources.contains(parts[2].lowercased())
            return ResourceType(group: parts[0], version: parts[1], resource: parts[2], kind: parts[2].capitalized, namespaced: namespaced, shortNames: [])
        default:
            return nil
        }
    }

    var body: some View {
        let secondary = ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
        VStack(spacing: 0) {
            ActiveContextSheetHeader(
                title: "Kubernetes Access Check",
                subtitle: "Uses the active context’s SelfSubjectAccessReview — equivalent to kubectl auth can-i.",
                disconnectedMessage: "No connected context is active — connect to a valid context to run an access review.",
                onClose: {
                    checkTask?.cancel()
                    dismiss()
                }
            )
            Divider()

            Form {
                if let prefill {
                    Section("Suggested Check") {
                        Text(prefill.summary)
                            .font(.callout)
                            .foregroundStyle(secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("Authorization Query") {
                    Picker("Resource", selection: $typeID) {
                        ForEach(availableTypes) { type in
                            Text(type.group.isEmpty ? type.kind : "\(type.kind) (\(type.group))").tag(type.id)
                        }
                    }
                    .disabled(isChecking)
                    Picker("Verb", selection: $verb) {
                        ForEach(["get", "list", "watch", "create", "update", "patch", "delete", "deletecollection"], id: \.self) { Text($0).tag($0) }
                    }
                    .disabled(isChecking)
                    if selectedType?.namespaced == true {
                        HStack(spacing: 8) {
                            TextField("Namespace (blank = all namespaces)", text: $namespace)
                                .disabled(isChecking)
                            Menu("Scope…") {
                                Button("All Namespaces (cluster-wide)") { namespace = "" }
                                if !quickScopeNamespaces.isEmpty {
                                    Divider()
                                    ForEach(quickScopeNamespaces, id: \.self) { ns in
                                        Button(ns) { namespace = ns }
                                    }
                                    if allQuickScopeNamespaces.count > Self.maxQuickScopeNamespaces {
                                        Divider()
                                        Text("+ \(allQuickScopeNamespaces.count - Self.maxQuickScopeNamespaces) more — type manually")
                                    }
                                }
                            }
                            .controlSize(.small)
                            .fixedSize()
                            .disabled(isChecking)
                        }
                        if hasInvalidNamespaceInput {
                            Label("Namespace “\(trimmedNamespace)” is not a valid DNS-1123 label (lowercase letters, digits, and hyphens).", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if trimmedNamespace.isEmpty {
                            Text("Blank namespace checks cluster-wide access across all namespaces. Enter a namespace to test least-privilege namespaced roles.")
                                .font(.caption)
                                .foregroundStyle(secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        TextField("Resource name (optional)", text: $name)
                            .disabled(isChecking)
                    } else {
                        TextField("Resource name (optional)", text: $name)
                            .disabled(isChecking)
                        if selectedType != nil {
                            Text("Cluster-scoped resource (no namespace parameter).")
                                .font(.caption)
                                .foregroundStyle(secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        TextField("Subresource (optional, e.g. log, exec, scale)", text: $subresource)
                            .disabled(isChecking)
                        Menu("Presets…") {
                            Button("None (primary resource)") { subresource = "" }
                            Divider()
                            ForEach(Self.subresourcePresets, id: \.self) { preset in
                                Button(preset) { subresource = preset }
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(isChecking)
                    }
                }

                Section("Permission Result") {
                    if isChecking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Evaluating \(currentTarget?.actionSummary ?? "access") with Kubernetes…")
                                .foregroundStyle(secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if let assessment {
                        assessmentContent(assessment)
                    } else {
                        Text("Select a discovered Kubernetes resource and run Check Access to query the API server.")
                            .foregroundStyle(secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal)

            Divider()
            HStack {
                Text("No resource is read or changed by this check.")
                    .font(.caption)
                    .foregroundStyle(secondary)
                Spacer()
                Button(hasStaleResult ? "Re-check Access" : "Check Access") { check() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmitCheck)
            }
            .padding()
        }
        .frame(minWidth: 680, minHeight: 510)
        .onChange(of: typeID) { _, _ in
            if selectedType?.namespaced != true { namespace = "" }
            if checkedTarget != currentTarget {
                review = nil
                checkedTarget = nil
                checkErrorCategory = nil
                checkError = nil
            }
        }
        .onDisappear { checkTask?.cancel() }
        .task {
            if let prefill, let match = availableTypes.first(where: { $0.gvr.caseInsensitiveCompare(prefill.gvr) == .orderedSame }) {
                typeID = match.id
            }
            if prefill != nil, canSubmitCheck {
                await performCheck()
            }
        }
    }

    @ViewBuilder
    private func assessmentContent(_ assessment: AccessReviewAssessment) -> some View {
        let color = stateColor(for: assessment.state)
        let secondary = ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(assessment.headline, systemImage: assessment.state.symbolName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(color)
                Spacer(minLength: 4)
                Text(assessment.state.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.14), in: Capsule())
            }
            .accessibilityIdentifier("accessCheck.resultState")

            Text(assessment.summary)
                .font(.callout)
                .foregroundStyle(secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let missingGrant = assessment.missingGrantSummary {
                Text(missingGrant)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if let evalWarning = assessment.evaluationWarning {
                Label("Authorizer evaluation warning: \(SensitiveMetadataRedactor.redactText(evalWarning))", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let reason = assessment.authorizerReason {
                Text("Authorizer reason: \(SensitiveMetadataRedactor.redactText(reason))")
                    .font(.caption)
                    .foregroundStyle(secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !assessment.recoverySteps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recommended next steps")
                        .font(.caption.weight(.semibold))
                    ForEach(Array(assessment.recoverySteps.enumerated()), id: \.offset) { _, step in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .font(.caption)
                                .foregroundStyle(secondary)
                            Text(step)
                                .font(.caption)
                                .foregroundStyle(secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .accessibilityIdentifier("accessCheck.guidance")
            }

            if assessment.suggestedScopeNamespace != nil
                || assessment.state == .error
                || (assessment.state == .unverified && assessment.evaluationWarning != nil) {
                WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    if let suggestedNS = assessment.suggestedScopeNamespace {
                        Button("Scope to “\(suggestedNS)” & Re-check") {
                            namespace = suggestedNS
                            check()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isChecking || store.connectionState != .ready)
                        .accessibilityIdentifier("accessCheck.scopeSuggestedNamespaceButton")
                    }
                    if assessment.state == .error || (assessment.state == .unverified && assessment.evaluationWarning != nil) {
                        Button("Retry Check") { check() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!canSubmitCheck)
                            .accessibilityIdentifier("accessCheck.retryButton")
                    }
                }
                .padding(.top, 2)
            }

            if let rawError = assessment.rawErrorDetail, !rawError.isEmpty {
                DiagnosticTechnicalDetailsDisclosure(rawDetail: rawError)
            }
        }
        .padding(.vertical, 2)
    }

    private func stateColor(for state: PermissionEvaluationState) -> Color {
        switch state {
        case .allowed: .green
        case .denied: .red
        case .unverified: .orange
        case .error: .orange
        }
    }

    private func check() {
        checkTask?.cancel()
        checkTask = Task { await performCheck() }
    }

    private func performCheck() async {
        guard canSubmitCheck, let selectedType else { return }
        let target = AccessCheckTarget(
            verb: verb,
            type: selectedType,
            namespace: namespace,
            name: name,
            subresource: subresource
        )
        isChecking = true
        review = nil
        checkedTarget = target
        checkErrorCategory = nil
        checkError = nil
        defer { isChecking = false }
        let result = await store.evaluateAccess(
            verb: target.verb,
            type: selectedType,
            namespace: target.namespace,
            name: target.name,
            subresource: target.subresource
        )
        guard !Task.isCancelled else { return }
        switch result {
        case let .success(value):
            review = value
        case let .failure(error):
            let classified = OperationalDiagnostic.classify(error)
            checkErrorCategory = classified.category
            checkError = classified.message
        }
    }
}
