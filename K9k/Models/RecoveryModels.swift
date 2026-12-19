import Foundation

/// File-level presence and readability reported by `kubeconfig.status`.
/// Never contains kubeconfig file contents, endpoints, or credentials.
struct KubeconfigFileStatus: Codable, Hashable, Identifiable, Sendable {
    let path: String
    let exists: Bool
    let readable: Bool
    let error: String?

    var id: String { path }
}

/// Credential-free kubeconfig onboarding and recovery snapshot from the helper.
struct KubeconfigStatus: Codable, Hashable, Sendable {
    let state: String
    let source: String
    let paths: [KubeconfigFileStatus]
    let currentContext: String?
    let activeContext: String?
    let contextCount: Int
    let diagnostics: [KubeconfigDiagnostic]
    let error: String?

    var sourceDisplayName: String {
        switch source {
        case "env": "KUBECONFIG environment"
        case "explicit": "Selected file"
        case "disposable": "Disposable-only session"
        case "default": "Default (~/.kube/config)"
        default: source
        }
    }

    var primaryPathDisplay: String {
        if paths.isEmpty {
            if source == "disposable" {
                return "No disposable kubeconfig selected"
            }
            return ProcessInfo.processInfo.environment["KUBECONFIG"] ?? "~/.kube/config"
        }
        return paths.map(\.path).joined(separator: ", ")
    }
}

enum CoreErrorCategory: String, Hashable, Sendable {
    case forbidden
    case unauthorized
    case notFound = "not_found"
    case conflict
    case badRequest = "bad_request"
    case unreachable
    case unavailable
    case kubeconfigMissing = "kubeconfig_missing"
    case kubeconfigInvalid = "kubeconfig_invalid"
    case contextNotSelected = "context_not_selected"
    case contextInvalid = "context_invalid"
    case readOnly = "read_only"
    case metricsUnavailable = "metrics_unavailable"
    case unknown
}

extension CoreError {
    var errorCategory: CoreErrorCategory {
        switch code {
        case "forbidden": return .forbidden
        case "read_only": return .readOnly
        case "metrics_unavailable": return .metricsUnavailable
        default: break
        }
        if let raw = details?.objectValue?["category"]?.stringValue,
           let parsed = CoreErrorCategory(rawValue: raw) {
            return parsed
        }
        let lower = message.lowercased()
        if lower.contains("forbidden") { return .forbidden }
        if lower.contains("unauthorized") { return .unauthorized }
        if lower.contains("not found") { return .notFound }
        if lower.contains("no usable kubernetes context") { return .contextNotSelected }
        if lower.contains("connection refused") || lower.contains("no such host") || lower.contains("i/o timeout") {
            return .unreachable
        }
        return .unknown
    }

    var statusCode: Int? { details?.objectValue?["statusCode"]?.intValue }
    var reason: String? { details?.objectValue?["reason"]?.stringValue }
    var verb: String? { details?.objectValue?["verb"]?.stringValue }
    var group: String? { details?.objectValue?["group"]?.stringValue }
    var version: String? { details?.objectValue?["version"]?.stringValue }
    var resource: String? { details?.objectValue?["resource"]?.stringValue }
    var subresource: String? { details?.objectValue?["subresource"]?.stringValue }
    var namespace: String? { details?.objectValue?["namespace"]?.stringValue }
    var resourceName: String? { details?.objectValue?["name"]?.stringValue }
    var scope: String? { details?.objectValue?["scope"]?.stringValue }
    var isRetryable: Bool { details?.objectValue?["retryable"]?.boolValue ?? false }

    var isPermissionError: Bool { errorCategory == .forbidden }
    var isAuthenticationError: Bool { errorCategory == .unauthorized }
    var isConfigError: Bool {
        switch errorCategory {
        case .kubeconfigMissing, .kubeconfigInvalid, .contextNotSelected, .contextInvalid:
            true
        default:
            false
        }
    }
}

/// Pre-populated parameters for opening `AccessCheckView` directly from any
/// permission-error recovery banner across the browser, inspector, logs, or
/// rollout workflows.
struct AccessCheckPrefill: Equatable, Hashable, Identifiable, Sendable {
    let gvr: String
    let verb: String
    let namespace: String
    let name: String
    let subresource: String
    let summary: String

    var id: String { "\(gvr)|\(verb)|\(namespace)|\(name)|\(subresource)" }
}

/// Single authoritative connection state shared by the sidebar, resource
/// browser, onboarding surface, and settings.
enum WorkspaceConnectionState: Equatable, Hashable, Sendable {
    case connecting
    case ready
    case needsKubeconfig
    case invalidKubeconfig
    case needsContextSelection
    case invalidContext
    case authenticationFailed
    case accessDenied
    case unreachable

    var isConnected: Bool { self == .ready }

    var sidebarStatusTitle: String {
        switch self {
        case .connecting: "Connecting…"
        case .ready: "Connected"
        case .needsKubeconfig: "Setup Required"
        case .invalidKubeconfig: "Invalid Kubeconfig"
        case .needsContextSelection: "Select a Context"
        case .invalidContext: "Context Issue"
        case .authenticationFailed: "Authentication Required"
        case .accessDenied: "Access Denied"
        case .unreachable: "Cluster Unreachable"
        }
    }

    var sidebarStatusSymbol: String {
        switch self {
        case .connecting: "arrow.triangle.2.circlepath"
        case .ready: "checkmark.shield"
        case .needsKubeconfig: "doc.badge.gearshape"
        case .invalidKubeconfig, .invalidContext: "exclamationmark.triangle.fill"
        case .needsContextSelection: "server.rack"
        case .authenticationFailed: "key.slash"
        case .accessDenied: "hand.raised.fill"
        case .unreachable: "wifi.exclamationmark"
        }
    }
}

/// Structured, human-readable recovery diagnostic rendered inline where an
/// operation failed instead of hiding behind an opaque modal alert.
struct OperationalDiagnostic: Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let category: CoreErrorCategory
    let title: String
    let explanation: String
    let recoveryHint: String
    let rawDetail: String
    let accessCheckPrefill: AccessCheckPrefill?
    let suggestedNamespace: String?
    let canRetry: Bool
    let canSwitchContext: Bool
    let canChooseKubeconfig: Bool
    let canSwitchToCurrentLogs: Bool

    static func classify(_ error: Error) -> (category: CoreErrorCategory, coreError: CoreError?, message: String) {
        if let coreError = error as? CoreError {
            return (coreError.errorCategory, coreError, coreError.message)
        }
        let message = error.localizedDescription
        let lower = message.lowercased()
        if lower.contains("forbidden") { return (.forbidden, nil, message) }
        if lower.contains("unauthorized") { return (.unauthorized, nil, message) }
        if lower.contains("not found") { return (.notFound, nil, message) }
        if lower.contains("connection refused") || lower.contains("no such host") || lower.contains("i/o timeout") {
            return (.unreachable, nil, message)
        }
        return (.unknown, nil, message)
    }

    static func forDiscovery(_ error: Error, contextName: String?) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let label = contextName.map { "context “\($0)”" } ?? "the selected context"
        switch category {
        case .unauthorized:
            return OperationalDiagnostic(
                id: "discovery-unauthorized-\(contextName ?? "")",
                category: .unauthorized,
                title: "Authentication Failed",
                explanation: "The API server rejected credentials for \(label).",
                recoveryHint: "Refresh your cluster credentials or login token, switch to another context, or reload kubeconfig.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        case .forbidden:
            return OperationalDiagnostic(
                id: "discovery-forbidden-\(contextName ?? "")",
                category: .forbidden,
                title: "API Discovery Permission Denied",
                explanation: "The active identity in \(label) is not authorized to read Kubernetes API discovery.",
                recoveryHint: "Check your RBAC grants with the cluster administrator or switch to a context with discovery read access.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .unreachable, .unavailable:
            return OperationalDiagnostic(
                id: "discovery-unreachable-\(contextName ?? "")",
                category: category,
                title: "Cluster Unreachable",
                explanation: "K9k could not reach the Kubernetes API server for \(label).",
                recoveryHint: "Confirm the cluster is running, verify VPN or network connectivity, or switch to another context.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "discovery-error-\(contextName ?? "")",
                category: category,
                title: "Could Not Connect to Cluster",
                explanation: "API discovery failed for \(label).",
                recoveryHint: "Retry the connection, switch contexts, or reload kubeconfig.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        }
    }

    static func forNamespaceList(_ error: Error, fallbackNamespace: String?) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let prefill = AccessCheckPrefill(
            gvr: "v1/namespaces", verb: "list", namespace: "", name: "", subresource: "",
            summary: "Check cluster-wide list access for namespaces"
        )
        let hint: String
        if let fallbackNamespace, !fallbackNamespace.isEmpty {
            hint = "Using namespace “\(fallbackNamespace)” from your context. You can enter another namespace you have access to from the Namespace menu."
        } else {
            hint = "Enter a specific namespace you have RBAC access to from the Namespace menu, or switch to a context with cluster namespace listing."
        }
        return OperationalDiagnostic(
            id: "namespaces-\(category.rawValue)",
            category: category,
            title: category == .forbidden ? "Cluster Namespace Listing Denied" : "Namespace List Unavailable",
            explanation: category == .forbidden
                ? "The active Kubernetes identity cannot list cluster-wide namespaces (list v1/namespaces)."
                : "K9k could not list namespaces from this cluster.",
            recoveryHint: hint,
            rawDetail: message,
            accessCheckPrefill: category == .forbidden ? prefill : nil,
            suggestedNamespace: fallbackNamespace,
            canRetry: true,
            canSwitchContext: true,
            canChooseKubeconfig: false,
            canSwitchToCurrentLogs: false
        )
    }

    static func forResourceList(
        _ error: Error,
        type: ResourceType,
        namespace: String,
        suggestedNamespace: String?
    ) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let isAllNamespaces = namespace == NamespaceSelection.all || namespace.isEmpty
        let effectiveNamespace = (type.namespaced && !isAllNamespaces) ? namespace : ""
        let prefill = AccessCheckPrefill(
            gvr: type.gvr,
            verb: "list",
            namespace: effectiveNamespace,
            name: "",
            subresource: "",
            summary: "Check list access for \(type.gvr)\(effectiveNamespace.isEmpty ? " (cluster-wide)" : " in \(effectiveNamespace)")"
        )

        switch category {
        case .forbidden:
            let scopeText: String
            let recoveryHint: String
            let namespaceSuggestion: String?
            if type.namespaced && isAllNamespaces {
                scopeText = "across all namespaces"
                namespaceSuggestion = (suggestedNamespace?.isEmpty == false && suggestedNamespace != NamespaceSelection.all) ? suggestedNamespace : "default"
                recoveryHint = "Least-privilege roles often deny cluster-wide listing while permitting a single namespace. Switch to namespace “\(namespaceSuggestion!)” or enter a namespace you can access."
            } else if type.namespaced {
                scopeText = "in namespace “\(namespace)”"
                namespaceSuggestion = nil
                recoveryHint = "Use Check Access to inspect RBAC for \(type.gvr), switch to a permitted namespace, or select another context."
            } else {
                scopeText = "at cluster scope"
                namespaceSuggestion = nil
                recoveryHint = "This resource is cluster-scoped. Use Check Access to verify permissions or switch to a context with read access."
            }
            return OperationalDiagnostic(
                id: "list-forbidden-\(type.id)-\(namespace)",
                category: .forbidden,
                title: "Permission Denied for \(type.kind)",
                explanation: "Your active identity cannot list \(type.gvr) \(scopeText).",
                recoveryHint: recoveryHint,
                rawDetail: message,
                accessCheckPrefill: prefill,
                suggestedNamespace: namespaceSuggestion,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .unauthorized:
            return OperationalDiagnostic(
                id: "list-unauthorized-\(type.id)",
                category: .unauthorized,
                title: "Authentication Expired or Rejected",
                explanation: "Kubernetes rejected your credentials while listing \(type.kind).",
                recoveryHint: "Refresh your kubeconfig token or exec credentials, then reload kubeconfig or retry.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "list-error-\(type.id)-\(namespace)",
                category: category,
                title: "Could Not Load \(type.kind)",
                explanation: "K9k could not list \(type.gvr).",
                recoveryHint: "Retry the request or verify cluster connectivity.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        }
    }

    static func forWatch(_ error: Error, type: ResourceType, namespace: String) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let effectiveNamespace = (type.namespaced && namespace != NamespaceSelection.all) ? namespace : ""
        let prefill = AccessCheckPrefill(
            gvr: type.gvr,
            verb: "watch",
            namespace: effectiveNamespace,
            name: "",
            subresource: "",
            summary: "Check watch access for \(type.gvr)"
        )
        return OperationalDiagnostic(
            id: "watch-\(category.rawValue)-\(type.id)-\(namespace)",
            category: category,
            title: category == .forbidden ? "Live Watch Permission Denied" : "Live Watch Unavailable",
            explanation: category == .forbidden
                ? "The list snapshot loaded, but your identity cannot watch \(type.gvr)."
                : "Live updates could not start for \(type.kind).",
            recoveryHint: "Use Refresh to reload manually, or check watch RBAC permissions.",
            rawDetail: message,
            accessCheckPrefill: category == .forbidden ? prefill : nil,
            suggestedNamespace: nil,
            canRetry: true,
            canSwitchContext: false,
            canChooseKubeconfig: false,
            canSwitchToCurrentLogs: false
        )
    }

    static func forResourceGet(_ error: Error, type: ResourceType, resource: ResourceSummary) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let prefill = AccessCheckPrefill(
            gvr: type.gvr,
            verb: "get",
            namespace: type.namespaced ? (resource.namespace ?? "") : "",
            name: resource.name,
            subresource: "",
            summary: "Check get access for \(type.kind) \(resource.name)"
        )
        switch category {
        case .forbidden:
            return OperationalDiagnostic(
                id: "get-forbidden-\(resource.id)",
                category: .forbidden,
                title: "Full Object Read Denied",
                explanation: "Summary columns loaded from the list view, but your identity cannot get \(type.gvr)/\(resource.name).",
                recoveryHint: "Raw JSON, annotations, container specs, and rollout details require `get` permission on this resource.",
                rawDetail: message,
                accessCheckPrefill: prefill,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .unauthorized:
            return OperationalDiagnostic(
                id: "get-unauthorized-\(resource.id)",
                category: .unauthorized,
                title: "Authentication Required for Details",
                explanation: "Kubernetes rejected your credentials while reading full details for \(resource.name).",
                recoveryHint: "Refresh your kubeconfig credentials, switch contexts, or reload kubeconfig and retry.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        case .notFound:
            return OperationalDiagnostic(
                id: "get-notfound-\(resource.id)",
                category: .notFound,
                title: "\(resource.kind) No Longer Exists",
                explanation: "\(resource.name) was deleted or replaced after the list loaded.",
                recoveryHint: "Refresh the resource list to inspect current objects.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "get-error-\(resource.id)",
                category: category,
                title: "Full Object Details Unavailable",
                explanation: "K9k could not read the complete object for \(resource.name).",
                recoveryHint: "Retry loading details or check cluster connectivity.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        }
    }

    static func forEvents(_ error: Error, resource: ResourceSummary) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let ns = resource.namespace ?? ""
        let prefill = AccessCheckPrefill(
            gvr: "v1/events",
            verb: "list",
            namespace: ns,
            name: "",
            subresource: "",
            summary: "Check list access for v1/events\(ns.isEmpty ? "" : " in \(ns)")"
        )
        return OperationalDiagnostic(
            id: "events-\(category.rawValue)-\(resource.id)",
            category: category,
            title: category == .forbidden ? "Events Access Denied" : (category == .unauthorized ? "Authentication Required" : "Events Unavailable"),
            explanation: category == .forbidden
                ? "Your active identity cannot list Kubernetes events\(ns.isEmpty ? "" : " in namespace “\(ns)”")."
                : "K9k could not load events for \(resource.name).",
            recoveryHint: category == .forbidden
                ? "Grant `list` on `v1/events` or use Check Access to verify your role. Automatic event polling is paused."
                : "Retry once cluster access is restored.",
            rawDetail: message,
            accessCheckPrefill: category == .forbidden ? prefill : nil,
            suggestedNamespace: nil,
            canRetry: true,
            canSwitchContext: category == .forbidden || category == .unauthorized,
            canChooseKubeconfig: category == .unauthorized,
            canSwitchToCurrentLogs: false
        )
    }

    static func forMetrics(_ error: Error, resource: ResourceSummary) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let metricResource = resource.kind == "Pod" ? "pods" : "nodes"
        let prefill = AccessCheckPrefill(
            gvr: "metrics.k8s.io/v1beta1/\(metricResource)",
            verb: "get",
            namespace: resource.kind == "Pod" ? (resource.namespace ?? "") : "",
            name: resource.name,
            subresource: "",
            summary: "Check metrics.k8s.io access for \(metricResource)"
        )
        switch category {
        case .forbidden:
            return OperationalDiagnostic(
                id: "metrics-forbidden-\(resource.id)",
                category: .forbidden,
                title: "Metrics Permission Denied",
                explanation: "Your active identity cannot read `metrics.k8s.io/v1beta1` \(metricResource) usage.",
                recoveryHint: "Check metrics RBAC grants or switch to a context with metrics read access.",
                rawDetail: message,
                accessCheckPrefill: prefill,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .metricsUnavailable:
            return OperationalDiagnostic(
                id: "metrics-unavailable-\(resource.id)",
                category: .metricsUnavailable,
                title: "Metrics API Unavailable",
                explanation: "This cluster does not currently serve `metrics.k8s.io/v1beta1`.",
                recoveryHint: "Install or check Metrics Server if you want live CPU and memory usage.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "metrics-error-\(resource.id)",
                category: category,
                title: "Metrics Unavailable",
                explanation: "K9k could not load resource metrics for \(resource.name).",
                recoveryHint: "Retry metrics or open Pulse diagnostics for details.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        }
    }

    static func forLogs(_ error: Error, resource: ResourceSummary, container: String, previous: Bool) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let ns = resource.namespace ?? ""
        let prefill = AccessCheckPrefill(
            gvr: "v1/pods",
            verb: "get",
            namespace: ns,
            name: resource.name,
            subresource: "log",
            summary: "Check get access for pods/log on \(resource.name)"
        )
        let lower = message.lowercased()
        if previous && (category == .badRequest || category == .notFound || lower.contains("previous terminated container") || lower.contains("not found")) {
            return OperationalDiagnostic(
                id: "logs-previous-missing-\(resource.id)-\(container)",
                category: .notFound,
                title: "No Previous Container Logs",
                explanation: "Container \(container.isEmpty ? "in \(resource.name)" : "“\(container)”") has no previous terminated instance to read.",
                recoveryHint: "Switch back to current container logs.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: true
            )
        }
        switch category {
        case .forbidden:
            return OperationalDiagnostic(
                id: "logs-forbidden-\(resource.id)-\(container)",
                category: .forbidden,
                title: "Pod Logs Access Denied",
                explanation: "Your active identity cannot read `pods/log` for \(resource.name) in namespace “\(ns)”.",
                recoveryHint: "Reading container logs requires `get` on the `pods/log` subresource, even when `get` or `list` on `pods` is allowed.",
                rawDetail: message,
                accessCheckPrefill: prefill,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .unauthorized:
            return OperationalDiagnostic(
                id: "logs-unauthorized-\(resource.id)",
                category: .unauthorized,
                title: "Authentication Failed",
                explanation: "Kubernetes rejected credentials while opening logs for \(resource.name).",
                recoveryHint: "Refresh credentials and retry.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "logs-error-\(resource.id)-\(container)",
                category: category,
                title: "Could Not Open Pod Logs",
                explanation: "K9k could not stream logs for \(resource.name)\(container.isEmpty ? "" : " (\(container))").",
                recoveryHint: lower.contains("waiting to start") || lower.contains("containercreating")
                    ? "Wait until the container starts, choose another container, or retry."
                    : "Retry opening the log stream or switch containers.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: previous
            )
        }
    }

    static func forRolloutHistory(_ error: Error, type: ResourceType, resource: ResourceSummary) -> OperationalDiagnostic {
        let (category, coreError, message) = classify(error)
        let defaultHistoryResource = (type.resource == "deployments" || type.resource == "replicasets") ? "replicasets" : "controllerrevisions"
        let deniedResource = (coreError?.resource?.isEmpty == false) ? coreError!.resource! : defaultHistoryResource
        let deniedGroup = (coreError?.group?.isEmpty == false) ? coreError!.group! : "apps"
        let deniedVerb: String
        if coreError?.verb == "get" || (deniedResource == type.resource && deniedResource != defaultHistoryResource) {
            deniedVerb = "get"
        } else if deniedResource == defaultHistoryResource {
            deniedVerb = "list"
        } else {
            deniedVerb = coreError?.verb ?? "list"
        }
        let deniedName = (coreError?.resourceName?.isEmpty == false) ? coreError!.resourceName! : resource.name
        let gvr = deniedGroup.isEmpty ? "v1/\(deniedResource)" : "\(deniedGroup)/v1/\(deniedResource)"
        let prefill = AccessCheckPrefill(
            gvr: gvr,
            verb: deniedVerb,
            namespace: resource.namespace ?? "",
            name: deniedVerb == "get" ? deniedName : "",
            subresource: "",
            summary: "Check \(deniedVerb) access for \(gvr) in \(resource.namespace ?? "")"
        )
        switch category {
        case .forbidden:
            return OperationalDiagnostic(
                id: "rollout-forbidden-\(resource.id)-\(deniedResource)",
                category: .forbidden,
                title: "Rollout History Access Denied",
                explanation: "Your active identity cannot \(deniedVerb) `\(gvr)` in namespace “\(resource.namespace ?? "")”.",
                recoveryHint: "Rollout history inspects owned `\(defaultHistoryResource)` alongside the workload. Use Check Access to verify RBAC grants.",
                rawDetail: message,
                accessCheckPrefill: prefill,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        case .unauthorized:
            return OperationalDiagnostic(
                id: "rollout-unauthorized-\(resource.id)",
                category: .unauthorized,
                title: "Authentication Failed",
                explanation: "Kubernetes rejected credentials while loading revision history.",
                recoveryHint: "Refresh credentials or switch context, then try again.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: true,
                canChooseKubeconfig: true,
                canSwitchToCurrentLogs: false
            )
        default:
            return OperationalDiagnostic(
                id: "rollout-error-\(resource.id)",
                category: category,
                title: "Rollout History Unavailable",
                explanation: "K9k could not load Kubernetes revision objects for \(resource.name).",
                recoveryHint: "Refresh the workload and try loading revision history again.",
                rawDetail: message,
                accessCheckPrefill: nil,
                suggestedNamespace: nil,
                canRetry: true,
                canSwitchContext: false,
                canChooseKubeconfig: false,
                canSwitchToCurrentLogs: false
            )
        }
    }

    static func forRolloutRollback(_ error: Error, history: RolloutHistory) -> OperationalDiagnostic {
        let (category, _, message) = classify(error)
        let prefill = AccessCheckPrefill(
            gvr: "apps/v1/deployments",
            verb: "update",
            namespace: history.namespace,
            name: history.workloadName,
            subresource: "",
            summary: "Check update access for Deployment \(history.workloadName)"
        )
        let recoveryHint: String
        switch category {
        case .forbidden:
            recoveryHint = "Rolling back replaces the Deployment template via Kubernetes `update` on `apps/v1/deployments`."
        case .readOnly:
            recoveryHint = "Use Cluster → Read-only Mode (⌥⌘L) or Settings (⌘,) to disable Read-only Mode before rolling back this Deployment."
        default:
            recoveryHint = "Review the error details and verify the target ReplicaSet is still inactive."
        }
        return OperationalDiagnostic(
            id: "rollback-\(category.rawValue)-\(history.namespace)-\(history.workloadName)",
            category: category,
            title: category == .forbidden ? "Rollback Permission Denied" : (category == .readOnly ? "Read-Only Mode Active" : "Rollback Failed"),
            explanation: category == .forbidden
                ? "Your active identity cannot update Deployment “\(history.workloadName)” in namespace “\(history.namespace)”."
                : (category == .readOnly ? "Disable Read-only Mode before rolling back a Deployment." : "K9k could not roll back Deployment “\(history.workloadName)”."),
            recoveryHint: recoveryHint,
            rawDetail: message,
            accessCheckPrefill: category == .forbidden ? prefill : nil,
            suggestedNamespace: nil,
            canRetry: false,
            canSwitchContext: category == .forbidden,
            canChooseKubeconfig: false,
            canSwitchToCurrentLogs: false
        )
    }
}

enum NamespaceValidator: Sendable {
    static func isValidDNS1123Label(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 63 else { return false }
        let scalars = Array(value.unicodeScalars)
        guard let first = scalars.first, let last = scalars.last,
              isLowerAlnum(first), isLowerAlnum(last) else { return false }
        return scalars.allSatisfy { isLowerAlnum($0) || $0 == "-" }
    }

    private static func isLowerAlnum(_ scalar: UnicodeScalar) -> Bool {
        (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
    }
}

/// Pure, filesystem-free redactor that strips secrets, tokens, PEM blocks,
/// URL credentials, and raw user home directory paths before rendering
/// onboarding notices or collapsed `Technical Details` metadata.
enum SensitiveMetadataRedactor: Sendable {
    static let redactedToken = "[REDACTED]"
    static let redactedPEM = "[REDACTED PEM]"

    static func defaultHomeDirectories() -> [String] {
        var candidates: [String] = []
        if let envHome = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envHome.isEmpty {
            candidates.append(envHome)
        }
        let accountHome = NSHomeDirectory().trimmingCharacters(in: .whitespacesAndNewlines)
        if !accountHome.isEmpty {
            candidates.append(accountHome)
        }
        return normalizeHomeDirectories(candidates)
    }

    static func redactPath(_ rawPath: String, homeDirectories: [String]? = nil) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return redactText(trimmed, homeDirectories: homeDirectories)
    }

    static func redactText(_ rawText: String, homeDirectories: [String]? = nil) -> String {
        guard !rawText.isEmpty else { return "" }
        var text = rawText

        // 1. PEM certificate/key blocks (complete multiline or truncated single-line header).
        text = replacingMatches(
            pattern: #"(?s)-----BEGIN [A-Z0-9 ]+-----.*?-----END [A-Z0-9 ]+-----"#,
            in: text,
            template: redactedPEM
        )
        text = replacingMatches(
            pattern: #"-----BEGIN [A-Z0-9 ]+-----[^\r\n]*"#,
            in: text,
            template: redactedPEM
        )

        // 2. Embedded URL credentials (e.g. https://user:pass@host).
        text = replacingMatches(
            pattern: #"(https?://)([^/\s:@]+):([^/\s@]+)@"#,
            in: text,
            template: "$1\(redactedToken)@"
        )

        // 3. Authorization headers / fields (quoted, then unquoted) before standalone Bearer/Basic.
        text = replacingMatches(
            pattern: #"(?i)(["']?authorization["']?\s*[:=]\s*)(["'])(?:(?:Bearer|Basic)\s+)?[^"'\r\n]+(\2)"#,
            in: text,
            template: "$1$2\(redactedToken)$3"
        )
        text = replacingMatches(
            pattern: #"(?i)(\bauthorization\s*[:=]\s*)(?!\[REDACTED(?: PEM)?\])(?:(?:Bearer|Basic)\s+)?(?:\[REDACTED(?: PEM)?\]|[^\s,;'"&)}\]]+)"#,
            in: text,
            template: "$1\(redactedToken)"
        )

        // 4. Standalone Bearer / Basic credentials and raw JWT tokens.
        text = replacingMatches(
            pattern: #"(?i)\b(Bearer|Basic)\s+([A-Za-z0-9._~+/=-]{4,})"#,
            in: text,
            template: "$1 \(redactedToken)"
        )
        text = replacingMatches(
            pattern: #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#,
            in: text,
            template: redactedToken
        )

        // 5. Sensitive key/value assignments in YAML, JSON, query strings, or logs.
        text = replacingMatches(
            pattern: #"(?i)((?:(?<![A-Za-z0-9_-])|["'])(?:certificate-authority-data|client-certificate-data|client-key-data|refresh[-_]token|access[-_]token|client[-_]secret|private[-_]key|id[-_]token|api[-_]?key|password|passwd|secret|token)["']?\s*[:=]\s*)(["'])[^"'\r\n]+(\2)"#,
            in: text,
            template: "$1$2\(redactedToken)$3"
        )
        text = replacingMatches(
            pattern: #"(?i)((?:(?<![A-Za-z0-9_-])|["'])(?:certificate-authority-data|client-certificate-data|client-key-data|refresh[-_]token|access[-_]token|client[-_]secret|private[-_]key|id[-_]token|api[-_]?key|password|passwd|secret|token)["']?\s*[:=]\s*)(?!\[REDACTED(?: PEM)?\])([^\s,;'"&)}\]]+)"#,
            in: text,
            template: "$1\(redactedToken)"
        )

        // 6. Explicit configured home directories (longest first) and generic /Users/<name> or /home/<name>.
        let homes = normalizeHomeDirectories(homeDirectories ?? defaultHomeDirectories())
        for home in homes {
            let escaped = NSRegularExpression.escapedPattern(for: home)
            text = replacingMatches(
                pattern: #"(?<![A-Za-z0-9_.-])"# + escaped + #"(?=/|[\s"':;,)\]}]|$|\.(?![A-Za-z0-9_.-]))"#,
                in: text,
                template: "~"
            )
        }
        text = replacingMatches(
            pattern: #"(?<![A-Za-z0-9_.-])(?:/private)?/(?:Users|home)/(?:[^/\s"':;,)\]}.]|\.(?![\s"':;,)\]}]|$))+"#,
            in: text,
            template: "~"
        )

        return text
    }

    private static func normalizeHomeDirectories(_ rawDirectories: [String]) -> [String] {
        var expanded = Set<String>()
        for raw in rawDirectories {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while cleaned.count > 1 && cleaned.hasSuffix("/") {
                cleaned.removeLast()
            }
            guard cleaned.count > 1 else { continue }
            expanded.insert(cleaned)
            if cleaned.hasPrefix("/private/var/") || cleaned.hasPrefix("/private/tmp/") || cleaned.hasPrefix("/private/Users/") {
                let stripped = String(cleaned.dropFirst("/private".count))
                if stripped.count > 1 { expanded.insert(stripped) }
            } else if cleaned.hasPrefix("/var/") || cleaned.hasPrefix("/tmp/") || cleaned.hasPrefix("/Users/") {
                expanded.insert("/private\(cleaned)")
            }
        }
        return expanded.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    private static func replacingMatches(pattern: String, in input: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}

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

/// Explicit step-by-step handoff item from first-run zero state into an active cluster.
struct OnboardingHandoffStep: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let number: Int
    let title: String
    let detail: String
    let status: OnboardingStepStatus
}

/// Authoritative readiness status describing whether setup can hand off into the browser.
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

/// Disposable-only session policy summary surfaced inline when isolation is active.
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

/// Safe, redacted metadata displayed inside a collapsed-by-default `Technical Details` disclosure.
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

/// Pure, SwiftUI-free input snapshot used to build `OnboardingRecoveryPresentation`.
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

/// Pure, unit-testable presentation model driving `OnboardingRecoveryView`.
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

        // Keep at most one collapsed Technical Details disclosure on screen at a time.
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
        let isRetryState = stateKind == .unreachable || stateKind == .authenticationFailed || stateKind == .accessDenied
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
            step1 = OnboardingHandoffStep(
                id: "choose",
                number: 1,
                title: step1Title,
                detail: "Select an explicit loopback HTTPS fixture outside ~/.kube (⇧⌘O).",
                status: .active
            )
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .missingKubeconfig:
            let explicitMissing = snapshot.kubeconfigStatus?.source == "explicit" || snapshot.kubeconfigStatus?.source == "env"
            step1 = OnboardingHandoffStep(
                id: "choose",
                number: 1,
                title: step1Title,
                detail: explicitMissing
                    ? "Configured file was not found. Choose another kubeconfig file or restore it and reload."
                    : "Choose a kubeconfig file (⇧⌘O) or create ~/.kube/config and reload.",
                status: explicitMissing ? .blocked : .active
            )
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .emptyKubeconfig:
            step1 = OnboardingHandoffStep(
                id: "choose",
                number: 1,
                title: step1Title,
                detail: "Loaded kubeconfig defines 0 contexts. Choose another file or add a context and reload.",
                status: .blocked
            )
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .malformedKubeconfig:
            step1 = OnboardingHandoffStep(
                id: "choose",
                number: 1,
                title: step1Title,
                detail: "Kubeconfig could not be read or parsed. Choose a valid file or inspect Technical Details.",
                status: .blocked
            )
            step2 = OnboardingHandoffStep(id: "verify", number: 2, title: step2Title, detail: step2DefaultDetail, status: .upcoming)
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .blockedByDisposablePolicy:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(
                id: "verify",
                number: 2,
                title: step2Title,
                detail: "Blocked by disposable-only policy. Choose a loopback fixture or switch to a permitted context.",
                status: .blocked
            )
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .invalidContext:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(
                id: "verify",
                number: 2,
                title: step2Title,
                detail: "Current context references are invalid. Inspect references or connect to a working context below.",
                status: .blocked
            )
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .needsContextSelection:
            step1 = OnboardingHandoffStep(id: "choose", number: 1, title: step1Title, detail: loadedContextsDetail, status: .completed)
            step2 = OnboardingHandoffStep(
                id: "verify",
                number: 2,
                title: step2Title,
                detail: "Pick one of the available contexts below or open Manage Contexts… (⇧⌘C).",
                status: .active
            )
            step3 = OnboardingHandoffStep(id: "browse", number: 3, title: step3Title, detail: step3DefaultDetail, status: .upcoming)

        case .connecting:
            let hasConfig = snapshot.kubeconfigStatus != nil
            let hasContext = snapshot.selectedContext != nil
            step1 = OnboardingHandoffStep(
                id: "choose",
                number: 1,
                title: step1Title,
                detail: hasConfig ? loadedContextsDetail : "Inspecting configured kubeconfig source…",
                status: hasConfig ? .completed : .active
            )
            step2 = OnboardingHandoffStep(
                id: "verify",
                number: 2,
                title: step2Title,
                detail: hasContext ? "Selected context “\(snapshot.selectedContext!.name)”." : "Resolving active kubeconfig context…",
                status: hasContext ? .completed : .active
            )
            step3 = OnboardingHandoffStep(
                id: "browse",
                number: 3,
                title: step3Title,
                detail: "Checking Kubernetes API discovery…",
                status: .active
            )

        case .authenticationFailed, .accessDenied, .unreachable:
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
        case .authenticationFailed, .accessDenied, .unreachable:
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
            // Keep default missing ~/.kube/config calm in zero state; surface Diagnostics
            // when an explicit or KUBECONFIG-configured file is missing or unreadable.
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
