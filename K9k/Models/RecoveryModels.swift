import Foundation

/// File-level presence and readability reported by `kubeconfig.status`.
/// Never contains kubeconfig file contents, endpoints, or credentials.
struct KubeconfigFileStatus: Codable, Hashable, Identifiable {
    let path: String
    let exists: Bool
    let readable: Bool
    let error: String?

    var id: String { path }
}

/// Credential-free kubeconfig onboarding and recovery snapshot from the helper.
struct KubeconfigStatus: Codable, Hashable {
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
struct AccessCheckPrefill: Equatable, Hashable, Identifiable {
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
enum WorkspaceConnectionState: Equatable, Hashable {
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
struct OperationalDiagnostic: Equatable, Hashable, Identifiable {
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
        let isAllNamespaces = namespace == "All Namespaces" || namespace.isEmpty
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
                namespaceSuggestion = (suggestedNamespace?.isEmpty == false && suggestedNamespace != "All Namespaces") ? suggestedNamespace : "default"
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
        let effectiveNamespace = (type.namespaced && namespace != "All Namespaces") ? namespace : ""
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

enum NamespaceValidator {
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
