import AppKit
import CoreFoundation
import Foundation

private final class WeakBox<Object: AnyObject> {
    weak var value: Object?

    init(_ value: Object) {
        self.value = value
    }
}

/// Pure in-process lifecycle regression suite for disposable quit cleanup (U4).
///
/// Safety guarantees:
/// - Strictly synthetic disposable suites and injected `NotificationCenter`s.
/// - Zero reads, writes, or removals against `UserDefaults.standard`, real user
///   preferences, `~/Library/Preferences` files, `~/.kube/config`, `k9k-core`,
///   network sockets, or GUI windows.
@main
struct DisposableQuitCleanupTests {
    @MainActor
    static func main() async {
        await testSynchronousWillTerminateCleanupAndPostShutdownIsolation()
        testObserverDeinitDetachesWithoutWipingSuite()
        testExactDisposableDomainSafetyGuard()
        print("DisposableQuitCleanupTests passed")
    }

    @MainActor
    private static func testSynchronousWillTerminateCleanupAndPostShutdownIsolation() async {
        let center = NotificationCenter()
        let config = AppRuntimeConfiguration.disposable(initialReadOnly: false)
        guard let suite = config.validatedDisposableSuiteName else {
            fatalError("disposable configuration must produce a valid com.k9k.app.disposable.<UUID> suite name")
        }
        defer { config.cleanupEphemeralDefaults() }

        let store = ClusterStore(configuration: config, notificationCenter: center)

        // Populate all disposable preference surfaces (ClusterStore defaults,
        // navigation history, saved queries, ImageScanPreferences, and AppStorage key).
        store.isReadOnly = true
        store.selectedNamespace = "team-a"
        store.toggleFavoriteNamespace("team-a")

        let podsType = ResourceType(
            group: "",
            version: "v1",
            resource: "pods",
            kind: "Pod",
            namespaced: true,
            shortNames: ["po"]
        )
        let syntheticContext = KubeContext(
            name: "synthetic-preview",
            cluster: "synthetic-cluster",
            user: "synthetic-user",
            namespace: "team-a",
            active: true
        )
        store.connectionState = .ready
        store.selectedContext = syntheticContext
        store.selectedResourceType = podsType
        store.saveSelectorQuery(named: "synthetic-pods", labelSelector: "app=web", fieldSelector: "")
        ImageScanPreferences.save(
            ImageScanConfiguration(
                executablePath: "/usr/bin/true",
                argumentTemplate: "{{image}}",
                reportFormat: .raw
            )
        )
        store.preferencesStore.set("synthetic-bastion", forKey: "hostSSH.target")

        let expectedKeys = [
            "k9k.readOnly",
            "k9k.selectedNamespace",
            "k9k.favoriteNamespaces",
            "k9k.resourceNavigationHistory.v1",
            "k9k.savedResourceQueries.v1",
            "k9k.imageScanConfiguration.v1",
            "hostSSH.target",
        ]
        let domainBefore = UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]
        for key in expectedKeys {
            precondition(
                domainBefore[key] != nil,
                "expected disposable suite to contain key '\(key)' before termination"
            )
        }
        precondition(!store.isShutDown, "store must not be shut down before willTerminateNotification")

        // Post synchronously and assert on the very next line (ZERO Task.yield / Task.sleep).
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        precondition(store.isShutDown, "willTerminateNotification must synchronously shut down ClusterStore")
        precondition(
            (UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]).isEmpty,
            "willTerminateNotification must synchronously remove disposable persistent domain"
        )
        precondition(
            store.preferencesStore.object(forKey: "k9k.selectedNamespace") == nil,
            "disposable preferencesStore must not retain k9k.selectedNamespace after termination"
        )
        precondition(
            AppRuntimeConfiguration.activePreferences === store.preferencesStore,
            "disposable shutdown must keep activePreferences bound to the isolated suite instead of falling back to .standard"
        )
        precondition(
            !AppRuntimeConfiguration.canWriteActivePreferences,
            "disposable shutdown must seal activePreferences against late writes"
        )

        // Idempotency: duplicate notification + explicit shutdown remain clean and empty.
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        store.shutdown()
        precondition(store.isShutDown, "store must remain shut down after repeated termination/shutdown")
        precondition(
            (UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]).isEmpty,
            "repeated termination/shutdown must keep disposable persistent domain empty"
        )
        precondition(!AppRuntimeConfiguration.canWriteActivePreferences, "activePreferences must remain sealed")

        // Post-shutdown mutation isolation: late SwiftUI/store mutations must never
        // recreate keys in the disposable suite or spawn k9k-core.
        let deploysType = ResourceType(
            group: "apps",
            version: "v1",
            resource: "deployments",
            kind: "Deployment",
            namespaced: true,
            shortNames: ["deploy"]
        )
        store.isReadOnly = false
        store.selectedNamespace = "team-b"
        store.favoriteNamespaces = ["team-b"]
        store.selectedResourceType = deploysType
        store.saveSelectorQuery(named: "post-shutdown-query", labelSelector: "app=late", fieldSelector: "")
        ImageScanPreferences.save(
            ImageScanConfiguration(
                executablePath: "/usr/bin/false",
                argumentTemplate: "{{image}}",
                reportFormat: .grypeJSON
            )
        )

        // Yield once so any cancelled readOnlyPolicySyncTask finishes without spawning k9k-core.
        await Task.yield()
        precondition(
            store.errorMessage == nil,
            "cancelled readOnlyPolicySyncTask must not spawn k9k-core or record an error, got: \(String(describing: store.errorMessage))"
        )
        precondition(
            (UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]).isEmpty,
            "post-shutdown mutations must not recreate keys in the disposable persistent domain"
        )
    }

    @MainActor
    private static func createAndDropDisposableStore(
        configuration: AppRuntimeConfiguration,
        notificationCenter: NotificationCenter,
        namespace: String
    ) -> WeakBox<ClusterStore> {
        let ephemeralStore = ClusterStore(configuration: configuration, notificationCenter: notificationCenter)
        ephemeralStore.selectedNamespace = namespace
        return WeakBox(ephemeralStore)
    }

    @MainActor
    private static func testObserverDeinitDetachesWithoutWipingSuite() {
        let deinitCenter = NotificationCenter()
        let deinitConfig = AppRuntimeConfiguration.disposable(initialReadOnly: false)
        guard let deinitSuite = deinitConfig.validatedDisposableSuiteName else {
            fatalError("expected valid disposable suite name for deinit test")
        }
        defer { deinitConfig.cleanupEphemeralDefaults() }

        let weakStore = autoreleasepool {
            createAndDropDisposableStore(
                configuration: deinitConfig,
                notificationCenter: deinitCenter,
                namespace: "team-persisted"
            )
        }
        precondition(weakStore.value == nil, "ephemeral ClusterStore must deallocate cleanly without observer retain cycles")
        precondition(
            UserDefaults(suiteName: deinitSuite)?.persistentDomain(forName: deinitSuite)?["k9k.selectedNamespace"] as? String == "team-persisted",
            "ClusterStore deinit must not wipe a disposable suite prematurely so cold-launch round-trips remain valid"
        )

        // Posting on the detached center must neither crash nor wipe the suite.
        deinitCenter.post(name: NSApplication.willTerminateNotification, object: nil)
        precondition(
            UserDefaults(suiteName: deinitSuite)?.persistentDomain(forName: deinitSuite)?["k9k.selectedNamespace"] as? String == "team-persisted",
            "detached termination observer must not wipe disposable suite after deinit"
        )

        precondition(
            deinitConfig.cleanupEphemeralDefaults(),
            "explicit cleanupEphemeralDefaults must succeed for a valid disposable configuration"
        )
        precondition(
            (UserDefaults(suiteName: deinitSuite)?.persistentDomain(forName: deinitSuite) ?? [:]).isEmpty,
            "explicit cleanupEphemeralDefaults must remove the disposable persistent domain"
        )
    }

    @MainActor
    private static func testExactDisposableDomainSafetyGuard() {
        let validSuite = "\(AppRuntimeConfiguration.disposableDefaultsSuitePrefix)\(UUID().uuidString)"
        precondition(
            AppRuntimeConfiguration.isValidDisposableSuiteName(validSuite),
            "expected valid disposable suite name to pass validation: \(validSuite)"
        )

        let invalidSuites = [
            "com.k9k.app",
            "com.k9k.app.disposable.",
            "com.k9k.app.disposable.not-a-uuid",
            "com.k9k.app.disposable.\(UUID().uuidString).extra",
            "com.k9k.app.disposable.\(UUID().uuidString)/../com.k9k.app",
        ]
        for candidate in invalidSuites {
            precondition(
                !AppRuntimeConfiguration.isValidDisposableSuiteName(candidate),
                "invalid disposable suite name must be rejected: \(candidate)"
            )
        }

        // Non-disposable configuration carrying a disposable-shaped synthetic suite must refuse cleanup.
        let syntheticDisposableSuite = "\(AppRuntimeConfiguration.disposableDefaultsSuitePrefix)\(UUID().uuidString)"
        let syntheticDisposableDefaults = UserDefaults(suiteName: syntheticDisposableSuite)
        syntheticDisposableDefaults?.set("keep-me", forKey: "sentinel")
        defer {
            syntheticDisposableDefaults?.removePersistentDomain(forName: syntheticDisposableSuite)
            _ = CFPreferencesAppSynchronize(syntheticDisposableSuite as CFString)
        }
        let nonDisposableWithSuite = AppRuntimeConfiguration(
            isDisposableOnly: false,
            ephemeralDefaultsSuiteName: syntheticDisposableSuite
        )
        precondition(
            nonDisposableWithSuite.validatedDisposableSuiteName == nil,
            "non-disposable configuration must not expose validatedDisposableSuiteName"
        )
        precondition(
            !nonDisposableWithSuite.cleanupEphemeralDefaults(),
            "non-disposable configuration must return false from cleanupEphemeralDefaults"
        )
        precondition(
            UserDefaults(suiteName: syntheticDisposableSuite)?.persistentDomain(forName: syntheticDisposableSuite)?["sentinel"] as? String == "keep-me",
            "refused cleanup on non-disposable configuration must leave synthetic sentinel untouched"
        )

        // Disposable configuration carrying a non-matching synthetic suite must refuse cleanup.
        let nonMatchingSuite = "com.k9k.synthetic.nonmatching.\(UUID().uuidString)"
        let nonMatchingDefaults = UserDefaults(suiteName: nonMatchingSuite)
        nonMatchingDefaults?.set("keep-me", forKey: "sentinel")
        defer {
            nonMatchingDefaults?.removePersistentDomain(forName: nonMatchingSuite)
            _ = CFPreferencesAppSynchronize(nonMatchingSuite as CFString)
        }
        let mismatchedDisposable = AppRuntimeConfiguration(
            isDisposableOnly: true,
            ephemeralDefaultsSuiteName: nonMatchingSuite
        )
        precondition(
            mismatchedDisposable.validatedDisposableSuiteName == nil,
            "non-matching suite name must fail validatedDisposableSuiteName"
        )
        precondition(
            !mismatchedDisposable.cleanupEphemeralDefaults(),
            "disposable configuration with non-matching suite must return false from cleanupEphemeralDefaults"
        )
        precondition(
            UserDefaults(suiteName: nonMatchingSuite)?.persistentDomain(forName: nonMatchingSuite)?["sentinel"] as? String == "keep-me",
            "refused cleanup on non-matching suite must leave synthetic sentinel untouched"
        )

        // Default non-disposable configuration must refuse cleanup.
        precondition(
            !AppRuntimeConfiguration(isDisposableOnly: false).cleanupEphemeralDefaults(),
            "default non-disposable configuration must return false from cleanupEphemeralDefaults"
        )
    }
}
