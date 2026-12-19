import Foundation

/// Contents of the toolbar Namespace favourites menu (issue #36).
///
/// Kept free of SwiftUI and ClusterStore so the rules can be exercised by a
/// standalone fixture test. On first launch All Namespaces is active and no
/// favourites exist, so the menu has no actions; the toolbar then disables it
/// and explains why instead of opening an empty menu.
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
    /// Favourites offered as quick selections, in stored order.
    let favorites: [String]

    init(selectedNamespace: String, favoriteNamespaces: [String]) {
        if selectedNamespace == Self.allNamespaces || selectedNamespace.isEmpty {
            toggle = nil
        } else if favoriteNamespaces.contains(selectedNamespace) {
            toggle = .remove(selectedNamespace)
        } else {
            toggle = .add(selectedNamespace)
        }
        favorites = favoriteNamespaces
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
