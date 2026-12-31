import Foundation

/// Contents of the toolbar Namespace menu (`Enter Namespace…`,
/// `Reload Namespaces`, favourite toggle, and cluster-filtered quick-switch
/// favourites).
///
/// Kept free of SwiftUI and ClusterStore so the rules can be exercised by a
/// standalone fixture test.
struct NamespaceFavoritesMenu: Equatable {
    static let allNamespaces = NamespaceSelection.all
    static let unavailableExplanation = "Choose a single namespace in the Namespace picker to favourite it."

    enum Toggle: Equatable {
        case add(String)
        case remove(String)

        var namespace: String {
            switch self {
            case .add(let namespace), .remove(let namespace): namespace
            }
        }

        var title: String {
            switch self {
            case .add: "Favourite Current Namespace"
            case .remove: "Remove Current Favourite"
            }
        }
    }

    /// Add/remove action for the selected namespace; nil for All Namespaces.
    let toggle: Toggle?
    /// Favourites offered as quick selections, in stored order (optionally
    /// filtered to namespaces present in the active cluster).
    let favorites: [String]

    init(selectedNamespace: String, favoriteNamespaces: [String], availableNamespaces: [String]? = nil) {
        if selectedNamespace == Self.allNamespaces || selectedNamespace.isEmpty {
            toggle = nil
        } else if favoriteNamespaces.contains(selectedNamespace) {
            toggle = .remove(selectedNamespace)
        } else {
            toggle = .add(selectedNamespace)
        }
        if let availableNamespaces {
            let allowed = Set(availableNamespaces)
            favorites = favoriteNamespaces.filter { allowed.contains($0) }
        } else {
            favorites = favoriteNamespaces
        }
    }

    /// True when the menu would open with no actions at all.
    var isEmpty: Bool { toggle == nil && favorites.isEmpty }

    /// A divider only separates the toggle from the favourites; it must never
    /// be the first item in the menu.
    var showsDivider: Bool { toggle != nil && !favorites.isEmpty }

    var help: String {
        isEmpty ? Self.unavailableExplanation : "Favourite the current namespace or switch to a favourite"
    }
}
