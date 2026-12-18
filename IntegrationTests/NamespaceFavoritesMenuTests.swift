import Foundation

/// Regression tests for issue #36: the toolbar Namespace menu must not open
/// empty on first launch. Fixture namespaces only; no cluster, kubeconfig or
/// UserDefaults are touched. Favourite toggling mirrors
/// ClusterStore.toggleFavoriteNamespace (append, then sort; remove in place).
@main
struct NamespaceFavoritesMenuTests {
    static let all = NamespaceFavoritesMenu.allNamespaces

    static func main() {
        freshStateDisablesMenuWithExplanation()
        selectingSingleNamespaceOffersFavourite()
        addingAndRemovingLastFavourite()
        favouritesUnderAllNamespacesHaveNoLeadingDivider()
        print("NamespaceFavoritesMenuTests: all scenarios passed")
    }

    static func toggled(_ namespace: String, in favorites: [String]) -> [String] {
        var favorites = favorites
        if let index = favorites.firstIndex(of: namespace) { favorites.remove(at: index) }
        else { favorites.append(namespace); favorites.sort() }
        return favorites
    }

    static func freshStateDisablesMenuWithExplanation() {
        let menu = NamespaceFavoritesMenu(selectedNamespace: all, favoriteNamespaces: [])
        precondition(menu.toggle == nil, "All Namespaces cannot be favourited")
        precondition(menu.favorites.isEmpty, "fresh state has no favourites")
        precondition(menu.isEmpty, "fresh state must be reported as empty so the toolbar disables the menu")
        precondition(!menu.showsDivider, "an empty menu has no divider")
        precondition(menu.help == NamespaceFavoritesMenu.unavailableExplanation, "disabled menu must explain how to enable it")
    }

    static func selectingSingleNamespaceOffersFavourite() {
        let menu = NamespaceFavoritesMenu(selectedNamespace: "fixture-a", favoriteNamespaces: [])
        precondition(menu.toggle == .add("fixture-a"), "a single namespace must be favouritable")
        precondition(menu.toggle?.title == "Favourite Current Namespace", "add title")
        precondition(!menu.isEmpty, "menu must be enabled once a single namespace is selected")
        precondition(!menu.showsDivider, "no divider without favourites")
        precondition(menu.help != NamespaceFavoritesMenu.unavailableExplanation, "enabled menu must not show the unavailable explanation")
    }

    static func addingAndRemovingLastFavourite() {
        var favorites: [String] = []
        favorites = toggled("fixture-a", in: favorites)
        let added = NamespaceFavoritesMenu(selectedNamespace: "fixture-a", favoriteNamespaces: favorites)
        precondition(added.toggle == .remove("fixture-a"), "favourited namespace offers removal")
        precondition(added.toggle?.title == "Remove Current Favourite", "remove title")
        precondition(added.favorites == ["fixture-a"], "favourite is listed")
        precondition(added.showsDivider, "divider separates toggle from favourites")

        // Back to All Namespaces with one favourite: menu stays usable.
        let browsingAll = NamespaceFavoritesMenu(selectedNamespace: all, favoriteNamespaces: favorites)
        precondition(!browsingAll.isEmpty && browsingAll.toggle == nil, "favourite shortcut keeps menu enabled under All Namespaces")

        // Remove the last favourite while it is selected.
        favorites = toggled("fixture-a", in: favorites)
        let removedWhileSelected = NamespaceFavoritesMenu(selectedNamespace: "fixture-a", favoriteNamespaces: favorites)
        precondition(removedWhileSelected.toggle == .add("fixture-a"), "removal flips back to add")
        precondition(removedWhileSelected.favorites.isEmpty && !removedWhileSelected.isEmpty, "selected namespace keeps menu enabled")

        // Returning to All Namespaces after removing the last favourite is the
        // first-launch state again and must disable the menu.
        let removedThenAll = NamespaceFavoritesMenu(selectedNamespace: all, favoriteNamespaces: favorites)
        precondition(removedThenAll == NamespaceFavoritesMenu(selectedNamespace: all, favoriteNamespaces: []), "matches fresh state")
        precondition(removedThenAll.isEmpty, "menu disabled after the last favourite is removed under All Namespaces")
    }

    static func favouritesUnderAllNamespacesHaveNoLeadingDivider() {
        let menu = NamespaceFavoritesMenu(selectedNamespace: all, favoriteNamespaces: ["fixture-a", "fixture-b"])
        precondition(!menu.showsDivider, "menu must not begin with a divider")
        precondition(menu.favorites == ["fixture-a", "fixture-b"], "favourites keep stored order")
    }
}
