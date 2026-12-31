import Foundation

/// Wave 4 regression tests covering quantity parsing, log buffering/tailing,
/// command palette gating & ranking, cluster-filtered favourites, column
/// sorting, canonical non-core API groups, and batched/generation-fenced logs.
@main
struct Wave4ViewsTests {
    @MainActor
    static func main() async {
        testKubernetesQuantityParser()
        testLogLineBufferAndTailState()
        testCommandPaletteMatcher()
        testNamespaceFavoritesFiltering()
        testK9sColumnSortComparator()
        await testClusterStoreWave4Helpers()
        print("Wave4ViewsTests passed")
    }

    private static func approx(_ a: Double, _ b: Double, tol: Double = 1e-3) -> Bool {
        abs(a - b) <= tol
    }

    private static func testKubernetesQuantityParser() {
        precondition(approx(KubernetesQuantityParser.cpuMillicores("250m"), 250), "250m")
        precondition(approx(KubernetesQuantityParser.cpuMillicores("1.5"), 1500), "1.5 cores")
        precondition(approx(KubernetesQuantityParser.cpuMillicores("2k"), 2_000_000), "2k cores")
        precondition(approx(KubernetesQuantityParser.cpuMillicores("500000000n"), 500), "500M nanos")
        precondition(approx(KubernetesQuantityParser.cpuMillicores("1e-1"), 100), "scientific notation")

        precondition(approx(KubernetesQuantityParser.memoryMiB("1024Ki"), 1), "1024Ki")
        precondition(approx(KubernetesQuantityParser.memoryMiB("2Gi"), 2048), "2Gi")
        precondition(approx(KubernetesQuantityParser.memoryMiB("1Ti"), 1_048_576), "1Ti")
        precondition(approx(KubernetesQuantityParser.memoryMiB("1Pi"), 1_073_741_824), "1Pi")
        precondition(approx(KubernetesQuantityParser.memoryMiB("1M"), 1_000_000 / 1_048_576), "1M SI")
        precondition(approx(KubernetesQuantityParser.memoryMiB("1G"), 1_000_000_000 / 1_048_576), "1G SI")
        precondition(KubernetesQuantityParser.memoryMiB("invalid") == 0, "invalid returns 0")
        precondition(KubernetesQuantityParser.memoryMiB(nil) == 0, "nil returns 0")
        precondition(KubernetesQuantityParser.memoryMiB("nan") == 0, "nan returns 0")
    }

    private static func testLogLineBufferAndTailState() {
        var lines: [String] = []
        var dropped = 0
        var appended = 0
        LogLineBuffer.appendBatch(["a", "b", "c"], to: &lines, droppedCount: &dropped, appendedCount: &appended, maximumLines: 4)
        LogLineBuffer.appendBatch(["d", "e", "f"], to: &lines, droppedCount: &dropped, appendedCount: &appended, maximumLines: 4)
        precondition(lines == ["c", "d", "e", "f"], "ring eviction mismatch: \(lines)")
        precondition(dropped == 2 && appended == 6, "counters mismatch: dropped=\(dropped) appended=\(appended)")

        let visible = LogLineBuffer.visibleLines(in: lines, appendedCount: appended, filter: "d")
        precondition(visible == [LogVisibleLine(id: 4, text: "d")], "monotonic ID mismatch: \(visible)")
        precondition(LogLineBuffer.latestVisibleLineID(in: lines, appendedCount: appended) == 6, "latest ID mismatch")

        var tail = LogTailState()
        precondition(!tail.showsJumpToLatest, "following tail must hide jump button")
        precondition(!tail.setFollowing(false), "pausing must not request scroll")
        precondition(tail.handleAppendedLineCountChange(from: 6, to: 9) == false, "paused arrival must not scroll")
        precondition(tail.showsJumpToLatest && tail.pendingLineCount == 3, "paused unread count mismatch")
        precondition(tail.jumpToLatest() && tail.isFollowing && !tail.showsJumpToLatest, "jumpToLatest must resume & clear")
    }

    private static func testCommandPaletteMatcher() {
        let contexts = [
            KubeContext(name: "dev", cluster: "dev-c", user: "u", namespace: "default", active: true),
            KubeContext(name: "prod", cluster: "prod-c", user: "u", namespace: "default", active: false),
        ]
        let pdb = ResourceType(group: "policy", version: "v1", resource: "poddisruptionbudgets", kind: "PodDisruptionBudget", namespaced: true, shortNames: ["pdb"])
        let pods = ResourceType(group: "", version: "v1", resource: "pods", kind: "Pod", namespaced: true, shortNames: ["po"])
        let deploys = ResourceType(group: "apps", version: "v1", resource: "deployments", kind: "Deployment", namespaced: true, shortNames: ["deploy"])

        // isBusy omits choose/reload kubeconfig.
        let busyItems = CommandPaletteMatcher.matches(
            query: "kubeconfig", contexts: contexts, activeContextID: "dev", isConnected: true,
            namespaces: ["All Namespaces", "default"], selectedNamespace: "default", isReadOnly: false,
            isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [pdb, pods, deploys], k9sAliases: [],
            resolveAlias: { _ in nil }, isBusy: true
        )
        precondition(!busyItems.contains(where: { $0.id == "cmd:choose-kubeconfig" || $0.id == "cmd:reload-kubeconfig" }), "isBusy must omit choose/reload kubeconfig")

        // isSwitchingContext omits contexts.
        let switchingItems = CommandPaletteMatcher.matches(
            query: "prod", contexts: contexts, activeContextID: "dev", isConnected: true,
            namespaces: ["All Namespaces", "default"], selectedNamespace: "default", isReadOnly: false,
            isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [pdb, pods, deploys], k9sAliases: [],
            resolveAlias: { _ in nil }, isSwitchingContext: true
        )
        precondition(!switchingItems.contains(where: { $0.id == "ctx:prod" }), "isSwitchingContext must omit contexts")

        // Empty query always includes resources even with many commands/contexts.
        let emptyItems = CommandPaletteMatcher.matches(
            query: "", contexts: contexts, activeContextID: "dev", isConnected: true,
            namespaces: ["All Namespaces", "default"], selectedNamespace: "default", isReadOnly: false,
            isPodSelected: true, canNavigateBack: true, canNavigateForward: true,
            recentNavigation: [], discoveredResources: [pdb, pods, deploys], k9sAliases: [],
            resolveAlias: { _ in nil }
        )
        precondition(emptyItems.contains(where: { $0.id == "res:\(pods.id)" }), "empty query must still include resources")

        // Exact match "pod" ranks Pod ahead of PodDisruptionBudget.
        let podQuery = CommandPaletteMatcher.matches(
            query: "pod", contexts: contexts, activeContextID: "dev", isConnected: true,
            namespaces: ["All Namespaces", "default"], selectedNamespace: "default", isReadOnly: false,
            isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [pdb, pods, deploys], k9sAliases: [],
            resolveAlias: { _ in nil }
        )
        let firstResource = podQuery.first { $0.id.hasPrefix("res:") }
        precondition(firstResource?.id == "res:\(pods.id)", "exact match Pod must rank before PodDisruptionBudget, got \(String(describing: firstResource?.title))")
    }

    private static func testNamespaceFavoritesFiltering() {
        let menu = NamespaceFavoritesMenu(
            selectedNamespace: "team-a",
            favoriteNamespaces: ["team-a", "other-cluster-ns", "team-b"],
            availableNamespaces: ["All Namespaces", "team-a", "team-b"]
        )
        precondition(menu.favorites == ["team-a", "team-b"], "favourites must filter to active cluster namespaces, got \(menu.favorites)")
    }

    private static func testK9sColumnSortComparator() {
        let pods = ResourceType(group: "", version: "v1", resource: "pods", kind: "Pod", namespaced: true, shortNames: ["po"])
        let col = K9sViewColumn.parse("NAME", for: pods)!
        let a = ResourceSummary(apiVersion: "v1", kind: "Pod", namespace: "default", name: "alpha", uid: "1", resourceVersion: "1", createdAt: .now, age: "1m", status: "Running", labels: nil, columns: nil, raw: nil)
        let b = ResourceSummary(apiVersion: "v1", kind: "Pod", namespace: "default", name: "zeta", uid: "2", resourceVersion: "1", createdAt: .now, age: "1m", status: "Running", labels: nil, columns: nil, raw: nil)
        let forward = K9sColumnSortComparator(column: col, order: .forward)
        let reverse = K9sColumnSortComparator(column: col, order: .reverse)
        precondition(forward.compare(a, b) == .orderedAscending, "forward comparator mismatch")
        precondition(reverse.compare(a, b) == .orderedDescending, "reverse comparator mismatch")
    }

    @MainActor
    private static func testClusterStoreWave4Helpers() async {
        let config = AppRuntimeConfiguration.disposable(initialReadOnly: true)
        let store = ClusterStore(configuration: config)
        defer { store.shutdown() }

        // Preferred canonical non-core API groups (CRD discovered first must NOT win).
        let calicoNetPol = ResourceType(group: "crd.projectcalico.org", version: "v1", resource: "networkpolicies", kind: "NetworkPolicy", namespaced: true, shortNames: [])
        let k8sNetPol = ResourceType(group: "networking.k8s.io", version: "v1", resource: "networkpolicies", kind: "NetworkPolicy", namespaced: true, shortNames: ["netpol"])
        let customDeploy = ResourceType(group: "custom.example.io", version: "v1", resource: "deployments", kind: "Deployment", namespaced: true, shortNames: [])
        let appsDeploy = ResourceType(group: "apps", version: "v1", resource: "deployments", kind: "Deployment", namespaced: true, shortNames: ["deploy"])
        store.discoveredResources = [calicoNetPol, k8sNetPol, customDeploy, appsDeploy]
        precondition(store.preferredResource(named: "networkpolicies") == k8sNetPol, "must prefer networking.k8s.io over CRD")
        precondition(store.preferredResource(named: "deployments") == appsDeploy, "must prefer apps over CRD")

        // Batched log flush and closeLogs(ifMatching:) generation guard.
        store.logGeneration = 7
        store.activeLogStreamID = "stream-7"
        store.pendingLogBatch = ["line-1", "line-2"]
        store.flushPendingLogLines()
        precondition(store.logLines == ["line-1", "line-2"] && store.appendedLogLineCount == 2, "flushPendingLogLines failed")
        await store.closeLogs(ifMatching: 6)
        precondition(store.activeLogStreamID == "stream-7", "stale closeLogs(ifMatching:) must not close newer stream")
        await store.closeLogs(ifMatching: 7)
        precondition(store.activeLogStreamID == nil, "matching closeLogs(ifMatching:) must close stream")
    }
}
