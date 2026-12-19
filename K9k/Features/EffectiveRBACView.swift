import SwiftUI

/// Explains direct Kubernetes RBAC declarations for a selected ServiceAccount,
/// User, or Group. It intentionally never calls SubjectAccessReview or makes
/// an impersonated authorization claim; the active-context access checker is
/// kept as a separate, authoritative operation.
struct EffectiveRBACView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let initialResource: ResourceSummary?
    @State private var subjectKind: String
    @State private var subjectName: String
    @State private var subjectNamespace: String
    @State private var bindingNamespace: String
    @State private var analysis: EffectiveRBACAnalysis?
    @State private var inspectionError: String?
    @State private var scopeFilter: EffectiveRBACScopeFilter = .all
    @State private var bindingSearchText = ""
    @State private var isLoading = false

    init(initialResource: ResourceSummary? = nil) {
        self.initialResource = initialResource
        let isServiceAccount = initialResource?.kind == "ServiceAccount"
        _subjectKind = State(initialValue: isServiceAccount ? "ServiceAccount" : "User")
        _subjectName = State(initialValue: isServiceAccount ? initialResource?.name ?? "" : "")
        _subjectNamespace = State(initialValue: isServiceAccount ? initialResource?.namespace ?? "" : "")
        _bindingNamespace = State(initialValue: "")
    }

    private var isServiceAccount: Bool { subjectKind == "ServiceAccount" }
    private var trimmedSubjectName: String { subjectName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSubjectNamespace: String { subjectNamespace.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBindingNamespace: String { bindingNamespace.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasInvalidSubjectNamespace: Bool {
        isServiceAccount && !trimmedSubjectNamespace.isEmpty && !NamespaceValidator.isValidDNS1123Label(trimmedSubjectNamespace)
    }

    private var hasInvalidBindingNamespace: Bool {
        !isServiceAccount && !trimmedBindingNamespace.isEmpty && !NamespaceValidator.isValidDNS1123Label(trimmedBindingNamespace)
    }

    private var canInspect: Bool {
        !trimmedSubjectName.isEmpty
            && (!isServiceAccount || !trimmedSubjectNamespace.isEmpty)
            && (!isServiceAccount || trimmedBindingNamespace.isEmpty || trimmedBindingNamespace == trimmedSubjectNamespace)
    }

    private var suggestedScopeNamespace: String? {
        guard let candidate = store.suggestedRecoveryNamespace?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              candidate != NamespaceSelection.all else { return nil }
        return candidate
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Effective RBAC")
                        .font(.headline)
                    Text("Explain direct RoleBinding and ClusterRoleBinding grants without impersonating a subject.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if store.connectionState == .ready, let context = store.selectedContext {
                        Text("Active context: \(context.name)\(context.namespace?.isEmpty == false ? " · Default namespace: \(context.namespace!)" : "")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("No connected context is active — select a working context before inspecting RBAC.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            Form {
                Section("Subject") {
                    Picker("Kind", selection: $subjectKind) {
                        Text("Service Account").tag("ServiceAccount")
                        Text("User").tag("User")
                        Text("Group").tag("Group")
                    }
                    TextField(isServiceAccount ? "Service account name" : "Subject name", text: $subjectName)
                    if isServiceAccount {
                        TextField("Namespace", text: $subjectNamespace)
                        if hasInvalidSubjectNamespace {
                            Label("Namespace “\(trimmedSubjectNamespace)” is not a valid DNS-1123 label.", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if !trimmedBindingNamespace.isEmpty && trimmedBindingNamespace != trimmedSubjectNamespace {
                            Label("A ServiceAccount’s RoleBindings are always read from its own namespace.", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        HStack(spacing: 8) {
                            TextField("Limit RoleBindings to namespace (optional)", text: $bindingNamespace)
                            if trimmedBindingNamespace.isEmpty, let suggested = suggestedScopeNamespace {
                                Button("Use “\(suggested)”") {
                                    bindingNamespace = suggested
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                        if hasInvalidBindingNamespace {
                            Label("Namespace “\(trimmedBindingNamespace)” is not a valid DNS-1123 label.", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Text("Leave blank to inspect matching RoleBindings across namespaces. Least-privilege roles without cluster-wide RBAC read access can limit this field to an allowed namespace.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section("Interpretation") {
                    Label("Static RBAC declaration view only — not an authoritative allow/deny decision.", systemImage: "info.circle")
                        .font(.caption)
                    Text("It does not resolve group membership, external authorizers, admission policy, or permissions inherited outside readable RBAC objects. Use Cluster → Check Access for the active kubeconfig identity.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if isLoading {
                    Section { ProgressView("Reading RBAC bindings…") }
                } else if let inspectionError {
                    errorSection(inspectionError)
                } else if let analysis {
                    analysisSections(analysis)
                } else {
                    Section("Bindings") {
                        Text("Inspect a subject to view its direct RoleBinding and ClusterRoleBinding grants.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack {
                if let analysis {
                    Text("\(analysis.coverageState.title) · \(analysis.bindings.count) direct binding\(analysis.bindings.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if inspectionError != nil {
                    Text("RBAC inspection failed — review error details or retry.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("Read-only Kubernetes API traversal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(analysis != nil ? "Re-inspect RBAC" : "Inspect RBAC") { inspect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canInspect || isLoading)
            }
            .padding()
        }
        .frame(minWidth: 780, idealWidth: 900, minHeight: 580, idealHeight: 720)
        .onChange(of: subjectKind) { _, kind in
            analysis = nil
            inspectionError = nil
            if kind == "ServiceAccount" { bindingNamespace = "" }
        }
        .onChange(of: subjectName) { _, _ in
            analysis = nil
            inspectionError = nil
        }
        .onChange(of: subjectNamespace) { _, _ in
            analysis = nil
            inspectionError = nil
        }
        .onChange(of: bindingNamespace) { _, _ in
            analysis = nil
            inspectionError = nil
        }
    }

    @ViewBuilder
    private func errorSection(_ message: String) -> some View {
        Section("Inspection Error") {
            VStack(alignment: .leading, spacing: 8) {
                Label("Could Not Inspect Effective RBAC", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("K9k could not query Kubernetes RBAC bindings for this subject. Verify that an active context is connected and retry.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                DiagnosticTechnicalDetailsDisclosure(rawDetail: message)
                Button("Retry Inspection") { inspect() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canInspect || isLoading)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func analysisSections(_ analysis: EffectiveRBACAnalysis) -> some View {
        let state = analysis.coverageState
        let stateColor = coverageColor(for: state)
        let filtered = analysis.filteredBindings(matching: bindingSearchText, scope: scopeFilter)

        Section("Coverage Summary") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(state.title, systemImage: state.symbolName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(stateColor)
                    Spacer(minLength: 4)
                    Text(state.badgeText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(stateColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(stateColor.opacity(0.14), in: Capsule())
                }
                .accessibilityIdentifier("effectiveRBAC.coverageState")

                LabeledContent("Evaluated declaration", value: analysis.subject.displayName)
                LabeledContent(
                    "Direct bindings",
                    value: "\(analysis.bindings.count) (\(analysis.clusterBindingCount) cluster, \(analysis.namespacedBindingCount) namespaced)"
                )
                LabeledContent(
                    "Resolved rules",
                    value: "\(analysis.totalRuleCount)\(analysis.unresolvedBindingCount > 0 ? " · \(analysis.unresolvedBindingCount) unresolved role\(analysis.unresolvedBindingCount == 1 ? "" : "s")" : "")"
                )

                if analysis.hasWildcardGrant {
                    Label("Includes wildcard (*) permissions — review carefully for least-privilege scope.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if analysis.truncated {
                    Label("Snapshot reached a safety ceiling; matching grants beyond the cap are not shown.", systemImage: "scope")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if state == .partial || state == .unreadable {
                    WrappingHStackLayout(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        if !isServiceAccount,
                           trimmedBindingNamespace.isEmpty,
                           analysis.hasRoleBindingListFailure,
                           let suggested = suggestedScopeNamespace {
                            Button("Limit RoleBindings to “\(suggested)” & Retry") {
                                bindingNamespace = suggested
                                inspect()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isLoading)
                        }
                        Button("Retry Inspection") { inspect() }
                            .controlSize(.small)
                            .disabled(!canInspect || isLoading)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.vertical, 2)
        }

        Section("Direct bindings") {
            if state == .unreadable {
                ContentUnavailableView(
                    "RBAC Bindings Could Not Be Verified",
                    systemImage: "hand.raised.fill",
                    description: Text("The active context lacked permission to list RBAC bindings in the requested scope. Absence of bindings here does not confirm zero grants — review Read Failures below, scope to an accessible namespace, or switch context.")
                )
            } else if analysis.bindings.isEmpty {
                ContentUnavailableView(
                    "No Direct Bindings Found",
                    systemImage: "person.crop.circle.badge.questionmark",
                    description: Text("No readable RoleBinding or ClusterRoleBinding directly names this subject in the inspected scope. Group membership and external authorizers are not evaluated.")
                )
            } else {
                if analysis.bindings.count > 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Filter bindings, roles, resources, or verbs…", text: $bindingSearchText)
                                .textFieldStyle(.roundedBorder)
                            if !bindingSearchText.isEmpty {
                                Button("Clear") { bindingSearchText = "" }
                                    .controlSize(.small)
                            }
                        }
                        Picker("Scope filter", selection: $scopeFilter) {
                            ForEach(EffectiveRBACScopeFilter.allCases) { scope in
                                Text(scope.rawValue).tag(scope)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }

                if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Text("No bindings match the current filter.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Clear Filter") {
                            bindingSearchText = ""
                            scopeFilter = .all
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else {
                    ForEach(filtered) { binding in
                        bindingDisclosure(binding)
                    }
                }
            }
        }

        if !analysis.readFailureWarnings.isEmpty {
            Section(analysis.truncated ? "Read Failures & Safety Limits" : "RBAC Read Warnings") {
                ForEach(analysis.readFailureWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func bindingDisclosure(_ binding: EffectiveRBACBinding) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("Role reference", value: binding.roleDisplayName)
                LabeledContent("Scope", value: binding.scopeDisplayName)
                if !binding.roleResolved {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(binding.warning ?? "The referenced role could not be read.", systemImage: binding.isDanglingRoleReference ? "xmark.octagon" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(binding.isDanglingRoleReference ? Color.red : Color.orange)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if binding.isUnresolvedPermissionDenied {
                            let targetRole = binding.roleKind == "ClusterRole"
                                ? "`clusterroles` at cluster scope"
                                : "`roles` in namespace “\(binding.namespace ?? "")”"
                            Text("Grant `get` on \(targetRole) or switch context to inspect its rules.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if binding.isDanglingRoleReference {
                            Text("Because the referenced \(binding.roleKind) does not exist, Kubernetes ignores this binding until the role is created.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if binding.rules.isEmpty {
                    Text("The referenced role currently has no rules.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(binding.rules.enumerated()), id: \.offset) { _, rule in
                        ruleCard(rule)
                    }
                }
            }
            .padding(.vertical, 6)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: binding.isClusterScoped ? "globe" : "link")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(binding.title).fontWeight(.medium)
                    Text(binding.scopeDisplayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(binding.roleDisplayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                bindingStatusBadge(binding)
            }
        }
    }

    @ViewBuilder
    private func bindingStatusBadge(_ binding: EffectiveRBACBinding) -> some View {
        if !binding.roleResolved {
            let label = binding.isDanglingRoleReference ? "Dangling Role" : (binding.isUnresolvedPermissionDenied ? "Read Denied" : "Unresolved")
            let color: Color = binding.isDanglingRoleReference ? .red : .orange
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.14), in: Capsule())
        } else if binding.hasWildcardRule {
            Text("Wildcard")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.14), in: Capsule())
        } else {
            Text("\(binding.rules.count) rule\(binding.rules.count == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func ruleCard(_ rule: EffectiveRBACRule) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(rule.verbs, id: \.self) { verb in
                    Text(verb)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(verb == "*" ? Color.orange : Color.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(verb == "*" ? Color.orange.opacity(0.16) : Color.primary.opacity(0.08), in: Capsule())
                }
                Spacer(minLength: 4)
                if rule.isWildcard {
                    Text("Wildcard")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                } else if rule.isReadOnlyRule {
                    Text("Read-only")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("API group", value: rule.groupDisplay).font(.caption)
            LabeledContent("Resources", value: rule.resourceDisplay).font(.caption)
            if !rule.resourceNames.isEmpty { LabeledContent("Resource names", value: rule.resourceNames.joined(separator: ", ")).font(.caption) }
            if !rule.nonResourceURLs.isEmpty { LabeledContent("Non-resource URLs", value: rule.nonResourceURLs.joined(separator: ", ")).font(.caption) }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func coverageColor(for state: EffectiveRBACCoverageState) -> Color {
        switch state {
        case .complete: .green
        case .partial: .orange
        case .unreadable: .red
        case .noDirectBindings: .secondary
        }
    }

    private func inspect() {
        guard canInspect else { return }
        isLoading = true
        analysis = nil
        inspectionError = nil
        bindingSearchText = ""
        scopeFilter = .all
        let previousErrorMessage = store.errorMessage
        Task {
            defer { isLoading = false }
            let result = await store.inspectEffectiveRBAC(
                subjectKind: subjectKind,
                subjectName: subjectName,
                subjectNamespace: subjectNamespace,
                bindingNamespace: isServiceAccount ? "" : bindingNamespace
            )
            if let result {
                analysis = result
            } else {
                let captured = store.errorMessage
                if let captured, !captured.isEmpty, captured != previousErrorMessage {
                    inspectionError = captured
                    store.errorMessage = nil
                } else {
                    inspectionError = "K9k could not inspect RBAC bindings for this subject. Verify the active context and retry."
                }
            }
        }
    }
}
