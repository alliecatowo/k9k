import Foundation

/// Top-level inspector tab selection shared between `WorkspaceCommandRouter`,
/// `K9kRootView`, and `ResourceInspectorView` without inverting App -> Feature
/// layer dependencies.
enum InspectorSection: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case overview = "Overview"
    case events = "Events"
    case raw = "Raw JSON"
    case metadata = "Metadata"

    var id: String { rawValue }
}
