import Foundation

/// A bounded, declarative explanation of RBAC bindings which directly name a
/// subject. This is intentionally not presented as a `can-i` result: external
/// authorizers and group membership remain outside the Kubernetes RBAC graph.
struct EffectiveRBACAnalysis: Codable, Hashable, Sendable {
    let subject: EffectiveRBACSubject
    let bindings: [EffectiveRBACBinding]
    let warnings: [String]
    let truncated: Bool

    private enum CodingKeys: String, CodingKey {
        case subject, bindings, warnings, truncated
    }

    init(
        subject: EffectiveRBACSubject,
        bindings: [EffectiveRBACBinding],
        warnings: [String],
        truncated: Bool
    ) {
        self.subject = subject
        self.bindings = bindings
        self.warnings = warnings
        self.truncated = truncated
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.subject = try container.decode(EffectiveRBACSubject.self, forKey: .subject)
        self.bindings = try container.decodeIfPresent([EffectiveRBACBinding].self, forKey: .bindings) ?? []
        self.warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        self.truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }

    var resolvedBindingCount: Int {
        bindings.filter(\.roleResolved).count
    }

    var unresolvedBindingCount: Int {
        bindings.count - resolvedBindingCount
    }

    var clusterBindingCount: Int {
        bindings.filter(\.isClusterScoped).count
    }

    var namespacedBindingCount: Int {
        bindings.count - clusterBindingCount
    }

    var totalRuleCount: Int {
        bindings.reduce(0) { $0 + $1.rules.count }
    }

    var hasWildcardGrant: Bool {
        bindings.contains(where: \.hasWildcardRule)
    }

    /// Operational RBAC read warnings (permission denials, API errors, or
    /// safety truncation ceilings) separated from the standard static-scope
    /// disclaimers so the UI can distinguish unreadable RBAC from zero grants.
    var readFailureWarnings: [String] {
        warnings.filter { !Self.isStaticDisclaimer($0) }
    }

    var hasRoleBindingListFailure: Bool {
        readFailureWarnings.contains { warning in
            let lower = warning.lowercased()
            return lower.contains("rolebindings") && !lower.contains("clusterrolebindings")
        }
    }

    var coverageState: EffectiveRBACCoverageState {
        if bindings.isEmpty {
            if truncated || !readFailureWarnings.isEmpty {
                return .unreadable
            }
            return .noDirectBindings
        }
        if truncated || unresolvedBindingCount > 0 || !readFailureWarnings.isEmpty {
            return .partial
        }
        return .complete
    }

    func filteredBindings(
        matching query: String,
        scope: EffectiveRBACScopeFilter = .all
    ) -> [EffectiveRBACBinding] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return bindings.filter { binding in
            switch scope {
            case .all:
                break
            case .cluster:
                guard binding.isClusterScoped else { return false }
            case .namespaced:
                guard !binding.isClusterScoped else { return false }
            case .unresolved:
                guard !binding.roleResolved else { return false }
            }
            guard !normalizedQuery.isEmpty else { return true }
            return binding.matches(query: normalizedQuery)
        }
    }

    private static func isStaticDisclaimer(_ warning: String) -> Bool {
        let lower = warning.lowercased()
        return lower.hasPrefix("static rbac explanation only")
            || lower.hasPrefix("external authorizers, admission policy")
    }
}

enum EffectiveRBACCoverageState: String, Hashable, Sendable {
    case complete
    case partial
    case unreadable
    case noDirectBindings

    var title: String {
        switch self {
        case .complete: "Static Grants Loaded"
        case .partial: "Partial / Unverified Snapshot"
        case .unreadable: "RBAC Read Blocked"
        case .noDirectBindings: "No Direct Bindings Found"
        }
    }

    var badgeText: String {
        switch self {
        case .complete: "Static Only"
        case .partial: "Unverified"
        case .unreadable: "Read Denied"
        case .noDirectBindings: "None Found"
        }
    }

    var symbolName: String {
        switch self {
        case .complete: "checkmark.shield"
        case .partial: "exclamationmark.shield.fill"
        case .unreadable: "hand.raised.fill"
        case .noDirectBindings: "person.crop.circle.badge.questionmark"
        }
    }
}

enum EffectiveRBACScopeFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "All"
    case cluster = "Cluster"
    case namespaced = "Namespaced"
    case unresolved = "Unresolved"

    var id: String { rawValue }
}

struct EffectiveRBACSubject: Codable, Hashable, Sendable {
    let kind: String
    let name: String
    let namespace: String?

    var displayName: String {
        if kind == "ServiceAccount", let namespace, !namespace.isEmpty {
            return "ServiceAccount / \(namespace)/\(name)"
        }
        return "\(kind) / \(name)"
    }
}

struct EffectiveRBACBinding: Codable, Hashable, Identifiable, Sendable {
    let kind: String
    let name: String
    let namespace: String?
    let roleKind: String
    let roleName: String
    let rules: [EffectiveRBACRule]
    let roleResolved: Bool
    let warning: String?

    private enum CodingKeys: String, CodingKey {
        case kind, name, namespace, roleKind, roleName, rules, roleResolved, warning
    }

    init(
        kind: String,
        name: String,
        namespace: String?,
        roleKind: String,
        roleName: String,
        rules: [EffectiveRBACRule],
        roleResolved: Bool,
        warning: String?
    ) {
        self.kind = kind
        self.name = name
        self.namespace = namespace
        self.roleKind = roleKind
        self.roleName = roleName
        self.rules = rules
        self.roleResolved = roleResolved
        self.warning = warning
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(String.self, forKey: .kind)
        self.name = try container.decode(String.self, forKey: .name)
        self.namespace = try container.decodeIfPresent(String.self, forKey: .namespace)
        self.roleKind = try container.decode(String.self, forKey: .roleKind)
        self.roleName = try container.decode(String.self, forKey: .roleName)
        self.rules = (try container.decodeIfPresent([EffectiveRBACRule].self, forKey: .rules) ?? []).enumerated().map { index, rule in
            EffectiveRBACRule(
                apiGroups: rule.apiGroups,
                resources: rule.resources,
                verbs: rule.verbs,
                resourceNames: rule.resourceNames,
                nonResourceURLs: rule.nonResourceURLs,
                ruleIndex: index
            )
        }
        self.roleResolved = try container.decode(Bool.self, forKey: .roleResolved)
        self.warning = try container.decodeIfPresent(String.self, forKey: .warning)
    }

    var id: String { "\(kind)/\(namespace ?? "")/\(name)" }
    var title: String { "\(kind) / \(name)" }
    var roleDisplayName: String { "\(roleKind) / \(roleName)" }
    var isClusterScoped: Bool { kind == "ClusterRoleBinding" }
    var scopeDisplayName: String {
        if let namespace, !namespace.isEmpty {
            return "Namespace: \(namespace)"
        }
        return "Cluster-wide"
    }
    var hasWildcardRule: Bool { rules.contains(where: \.isWildcard) }

    var isUnresolvedPermissionDenied: Bool {
        guard !roleResolved, let warning else { return false }
        let lower = warning.lowercased()
        return lower.contains("forbidden") || lower.contains("permission denied")
    }

    var isDanglingRoleReference: Bool {
        guard !roleResolved, let warning else { return false }
        let lower = warning.lowercased()
        return lower.contains("not found") || lower.contains("dangling")
    }

    func matches(query: String) -> Bool {
        if name.lowercased().contains(query)
            || kind.lowercased().contains(query)
            || roleKind.lowercased().contains(query)
            || roleName.lowercased().contains(query)
            || (namespace?.lowercased().contains(query) == true)
            || (warning?.lowercased().contains(query) == true) {
            return true
        }
        return rules.contains { rule in
            rule.verbs.contains(where: { $0.lowercased().contains(query) })
                || rule.resources.contains(where: { $0.lowercased().contains(query) })
                || rule.apiGroups.contains(where: { ($0.isEmpty ? "core" : $0).lowercased().contains(query) })
                || rule.resourceNames.contains(where: { $0.lowercased().contains(query) })
                || rule.nonResourceURLs.contains(where: { $0.lowercased().contains(query) })
        }
    }
}

struct EffectiveRBACRule: Codable, Hashable, Identifiable, Sendable {
    let apiGroups: [String]
    let resources: [String]
    let verbs: [String]
    let resourceNames: [String]
    let nonResourceURLs: [String]
    let ruleIndex: Int

    private enum CodingKeys: String, CodingKey {
        case apiGroups, resources, verbs, resourceNames, nonResourceURLs
    }

    init(
        apiGroups: [String],
        resources: [String],
        verbs: [String],
        resourceNames: [String],
        nonResourceURLs: [String],
        ruleIndex: Int = 0
    ) {
        self.apiGroups = apiGroups
        self.resources = resources
        self.verbs = verbs
        self.resourceNames = resourceNames
        self.nonResourceURLs = nonResourceURLs
        self.ruleIndex = ruleIndex
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.apiGroups = try container.decodeIfPresent([String].self, forKey: .apiGroups) ?? []
        self.resources = try container.decodeIfPresent([String].self, forKey: .resources) ?? []
        self.verbs = try container.decodeIfPresent([String].self, forKey: .verbs) ?? []
        self.resourceNames = try container.decodeIfPresent([String].self, forKey: .resourceNames) ?? []
        self.nonResourceURLs = try container.decodeIfPresent([String].self, forKey: .nonResourceURLs) ?? []
        self.ruleIndex = 0
    }

    var id: String {
        [String(ruleIndex), verbs.joined(separator: ","), apiGroups.joined(separator: ","), resources.joined(separator: ","), resourceNames.joined(separator: ","), nonResourceURLs.joined(separator: ",")].joined(separator: "|")
    }
    var groupDisplay: String { apiGroups.isEmpty ? "core" : apiGroups.map { $0.isEmpty ? "core" : $0 }.joined(separator: ", ") }
    var resourceDisplay: String { resources.isEmpty ? "—" : resources.joined(separator: ", ") }
    var isWildcard: Bool {
        verbs.contains("*")
            || resources.contains(where: { $0.contains("*") })
            || apiGroups.contains("*")
            || nonResourceURLs.contains("*")
    }
    var isReadOnlyRule: Bool { !verbs.isEmpty && verbs.allSatisfy { Self.readOnlyVerbs.contains($0.lowercased()) } }

    private static let readOnlyVerbs: Set<String> = ["get", "list", "watch"]
}

/// Clear four-state authorization outcome for `AccessCheckView` and permission
/// guidance surfaces.
enum PermissionEvaluationState: String, Hashable, Sendable {
    case allowed
    case denied
    case unverified
    case error

    var title: String {
        switch self {
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .unverified: "Unverified"
        case .error: "Error"
        }
    }

    var symbolName: String {
        switch self {
        case .allowed: "checkmark.shield.fill"
        case .denied: "xmark.shield.fill"
        case .unverified: "questionmark.diamond.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }
}

/// Immutable snapshot of the resource/verb/scope parameters evaluated in one
/// SelfSubjectAccessReview check.
struct AccessCheckTarget: Equatable, Hashable, Sendable {
    let verb: String
    let group: String
    let version: String
    let resource: String
    let kind: String
    let namespaced: Bool
    let namespace: String
    let name: String
    let subresource: String

    init(
        verb: String,
        group: String,
        version: String,
        resource: String,
        kind: String,
        namespaced: Bool,
        namespace: String,
        name: String,
        subresource: String
    ) {
        self.verb = verb.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = group.trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resource = resource.trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        self.namespaced = namespaced
        self.namespace = namespaced ? namespace.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.subresource = subresource.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(verb: String, type: ResourceType, namespace: String, name: String, subresource: String) {
        self.init(
            verb: verb,
            group: type.group,
            version: type.version,
            resource: type.resource,
            kind: type.kind,
            namespaced: type.namespaced,
            namespace: namespace,
            name: name,
            subresource: subresource
        )
    }

    var groupDisplay: String {
        group.isEmpty ? "core (\"\")" : group
    }

    var resourcePath: String {
        let base = subresource.isEmpty ? resource : "\(resource)/\(subresource)"
        if group.isEmpty {
            return version.isEmpty ? base : "\(version)/\(base)"
        }
        return version.isEmpty ? "\(group)/\(base)" : "\(group)/\(version)/\(base)"
    }

    var rbacResourceName: String {
        subresource.isEmpty ? resource : "\(resource)/\(subresource)"
    }

    var isClusterWideNamespacedCheck: Bool {
        namespaced && namespace.isEmpty
    }

    var scopeDescription: String {
        if !namespaced {
            return name.isEmpty ? "at cluster scope" : "for “\(name)” at cluster scope"
        }
        if namespace.isEmpty {
            return name.isEmpty ? "across all namespaces (cluster scope)" : "for “\(name)” across all namespaces"
        }
        return name.isEmpty ? "in namespace “\(namespace)”" : "for “\(name)” in namespace “\(namespace)”"
    }

    var actionSummary: String {
        "\(verb) \(resourcePath) \(scopeDescription)"
    }

    var isMutatingVerb: Bool {
        Self.mutatingVerbs.contains(verb.lowercased())
    }

    private static let mutatingVerbs: Set<String> = [
        "create", "update", "patch", "delete", "deletecollection",
        "bind", "escalate", "impersonate",
    ]
}

/// Pure presentation and least-privilege recovery assessment for an access check.
struct AccessReviewAssessment: Equatable, Hashable, Sendable {
    let state: PermissionEvaluationState
    let headline: String
    let summary: String
    let missingGrantSummary: String?
    let recoverySteps: [String]
    let suggestedScopeNamespace: String?
    let authorizerReason: String?
    let evaluationWarning: String?
    let rawErrorDetail: String?

    static func evaluate(
        review: AccessReview,
        target: AccessCheckTarget,
        suggestedNamespace: String?
    ) -> AccessReviewAssessment {
        let reason = review.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedReason = (reason?.isEmpty == false) ? reason : nil
        let evalErr = review.evaluationError?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEvalErr = (evalErr?.isEmpty == false) ? evalErr : nil

        if review.allowed {
            return AccessReviewAssessment(
                state: .allowed,
                headline: "Allowed",
                summary: "The active context is authorized to \(target.actionSummary).",
                missingGrantSummary: nil,
                recoverySteps: [],
                suggestedScopeNamespace: nil,
                authorizerReason: normalizedReason,
                evaluationWarning: normalizedEvalErr,
                rawErrorDetail: nil
            )
        }

        if let normalizedEvalErr {
            return AccessReviewAssessment(
                state: .unverified,
                headline: "Unverified — Authorizer Evaluation Error",
                summary: "Kubernetes returned an evaluation error while checking \(target.actionSummary). Permission could not be confirmed.",
                missingGrantSummary: "Target: verb “\(target.verb)” on “\(target.rbacResourceName)” (API group \(target.groupDisplay)) \(target.scopeDescription).",
                recoverySteps: [
                    "Retry the access check in case a webhook or external authorizer was transiently unavailable.",
                    "Inspect the evaluation error below or contact your cluster administrator.",
                ],
                suggestedScopeNamespace: nil,
                authorizerReason: normalizedReason,
                evaluationWarning: normalizedEvalErr,
                rawErrorDetail: nil
            )
        }

        let normalizedSuggestion: String? = {
            guard target.isClusterWideNamespacedCheck,
                  let candidate = suggestedNamespace?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty,
                  candidate != NamespaceSelection.all else { return nil }
            return candidate
        }()

        let denialHeadline = review.denied ? "Denied by Authorizer" : "Denied (No Matching RBAC Grant)"
        let denialSummary = review.denied
            ? "An authorizer explicitly denied \(target.actionSummary)."
            : "No RBAC Role or ClusterRole bound to this identity permits \(target.actionSummary)."
        let missingGrant = "Missing permission: verb “\(target.verb)” on “\(target.rbacResourceName)” (API group \(target.groupDisplay)) \(target.scopeDescription)."

        var steps: [String] = []
        if target.isClusterWideNamespacedCheck {
            if let ns = normalizedSuggestion {
                steps.append("Scope this check to namespace “\(ns)” — least-privilege roles commonly deny cluster-wide access while permitting a single namespace.")
            } else {
                steps.append("Enter a specific namespace you have access to and re-check — least-privilege roles commonly deny cluster-wide access while permitting one namespace.")
            }
        }
        if target.resource.lowercased() == "namespaces" && target.verb.lowercased() == "list" {
            steps.append("Cluster-wide namespace listing is optional in K9k. You can stay on this context and enter a specific namespace from the Namespace menu.")
        }
        switch target.subresource.lowercased() {
        case "log":
            steps.append("Container logs require `get` on the `pods/log` subresource separately from `get` or `list` on `pods`.")
        case "exec", "attach", "portforward":
            steps.append("Interactive `pods/\(target.subresource.lowercased())` access requires `create` on the `pods/\(target.subresource.lowercased())` subresource.")
        case "ephemeralcontainers":
            steps.append("Adding debug containers requires `update` on `pods/ephemeralcontainers`.")
        default:
            break
        }
        if target.isMutatingVerb {
            steps.append("This is a mutating action. Keep Read-only Mode enabled unless changes are intended, or request a narrowly scoped Role/RoleBinding.")
        }
        if steps.isEmpty {
            if target.namespaced && !target.namespace.isEmpty {
                steps.append("Request a Role/RoleBinding in namespace “\(target.namespace)” granting `\(target.verb)` on `\(target.rbacResourceName)`, or switch to an authorized context.")
            } else {
                steps.append("Request a ClusterRole/ClusterRoleBinding granting `\(target.verb)` on `\(target.rbacResourceName)`, or switch to an authorized context.")
            }
        } else {
            steps.append("Or switch to another kubeconfig context whose identity holds the required grant.")
        }

        return AccessReviewAssessment(
            state: .denied,
            headline: denialHeadline,
            summary: denialSummary,
            missingGrantSummary: missingGrant,
            recoverySteps: steps,
            suggestedScopeNamespace: normalizedSuggestion,
            authorizerReason: normalizedReason,
            evaluationWarning: nil,
            rawErrorDetail: nil
        )
    }

    static func unverifiedPending(
        target: AccessCheckTarget,
        inputsChangedAfterPreviousCheck: Bool
    ) -> AccessReviewAssessment {
        AccessReviewAssessment(
            state: .unverified,
            headline: inputsChangedAfterPreviousCheck ? "Unverified — Inputs Changed" : "Not Checked Yet",
            summary: inputsChangedAfterPreviousCheck
                ? "Run Check Access again to evaluate \(target.actionSummary)."
                : "Run Check Access to evaluate \(target.actionSummary) with Kubernetes SelfSubjectAccessReview.",
            missingGrantSummary: nil,
            recoverySteps: [],
            suggestedScopeNamespace: nil,
            authorizerReason: nil,
            evaluationWarning: nil,
            rawErrorDetail: nil
        )
    }

    static func failure(
        category: CoreErrorCategory,
        message: String,
        target: AccessCheckTarget?
    ) -> AccessReviewAssessment {
        let targetText = target.map { " while checking \($0.actionSummary)" } ?? ""
        let headline: String
        let summary: String
        let steps: [String]
        switch category {
        case .unauthorized:
            headline = "Authentication Failed"
            summary = "The API server rejected this context’s credentials\(targetText)."
            steps = [
                "Refresh your cluster credentials or login token, reload kubeconfig, and retry.",
                "Or switch to another authenticated context.",
            ]
        case .forbidden:
            headline = "Access Review Permission Denied"
            summary = "The active identity is not permitted to create `authorization.k8s.io/v1` `selfsubjectaccessreviews`\(targetText)."
            steps = [
                "Grant `create` on `selfsubjectaccessreviews` in API group `authorization.k8s.io`, or switch to a context that permits self access reviews.",
            ]
        case .contextNotSelected, .contextInvalid, .kubeconfigMissing, .kubeconfigInvalid:
            headline = "No Connected Context"
            summary = "K9k needs an active, valid kubeconfig context before evaluating Kubernetes access."
            steps = [
                "Open Manage Contexts or reload kubeconfig, select a working context, and retry.",
            ]
        case .unreachable, .unavailable:
            headline = "Cluster Unreachable"
            summary = "K9k could not reach the Kubernetes API server\(targetText)."
            steps = [
                "Confirm the cluster and network/VPN connection are available, then retry.",
                "Or switch to another reachable kubeconfig context.",
            ]
        default:
            headline = "Access Check Error"
            summary = "K9k could not complete the SelfSubjectAccessReview\(targetText)."
            steps = [
                "Retry the check or expand Technical Details below to inspect the API error.",
            ]
        }

        return AccessReviewAssessment(
            state: .error,
            headline: headline,
            summary: summary,
            missingGrantSummary: target.map { "Target: \($0.actionSummary)" },
            recoverySteps: steps,
            suggestedScopeNamespace: nil,
            authorizerReason: nil,
            evaluationWarning: nil,
            rawErrorDetail: message
        )
    }
}
