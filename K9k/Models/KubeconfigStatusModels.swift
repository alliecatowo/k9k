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
            if let env = ProcessInfo.processInfo.environment["KUBECONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !env.isEmpty {
                return env
            }
            return "~/.kube/config"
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
    case helperMissing = "helper_missing"
    case helperExited = "helper_exited"
    case protocolError = "protocol_error"
    case contextSwitching = "context_switching"
    case staleConflict = "stale_conflict"
    case unknown
}

extension CoreError {
    var errorCategory: CoreErrorCategory {
        switch code {
        case "forbidden": return .forbidden
        case "read_only": return .readOnly
        case "metrics_unavailable": return .metricsUnavailable
        case "helperMissing": return .helperMissing
        case "helperExited", "helperStopped", "transport": return .helperExited
        case "protocol", "parse_error", "marshal_error", "unsupported_version": return .protocolError
        case "context_switching", "context_switched": return .contextSwitching
        case "identity_mismatch", "stale_release", "manifest_conflict": return .staleConflict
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

    var reason: String? { details?.objectValue?["reason"]?.stringValue }
    var verb: String? { details?.objectValue?["verb"]?.stringValue }
    var group: String? { details?.objectValue?["group"]?.stringValue }
    var version: String? { details?.objectValue?["version"]?.stringValue }
    var resource: String? { details?.objectValue?["resource"]?.stringValue }
    var namespace: String? { details?.objectValue?["namespace"]?.stringValue }
    var resourceName: String? { details?.objectValue?["name"]?.stringValue }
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
