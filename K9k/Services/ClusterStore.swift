import Foundation
import Observation
import AppKit

@MainActor
@Observable
final class ClusterStore {
    let runtimeConfiguration: AppRuntimeConfiguration
    let defaults: UserDefaults
    var isInitializing = true
    private(set) var isShutDown = false
    var canPersistPreferences: Bool { !isInitializing && !isShutDown }
    var hasAttemptedInitialConnect = false
    var hasAppliedInitialKubeconfigPath = false
    let terminationObserver = TerminationObserver()
    var readOnlyPolicySyncTask: Task<Void, Never>?
    var watchReconnectTask: Task<Void, Never>?
    var watchHydrationTask: Task<Void, Never>?
    var watchCoalesceTask: Task<Void, Never>?

    var isDisposableOnly: Bool { runtimeConfiguration.isDisposableOnly }
    var preferencesStore: UserDefaults { defaults }
    var contexts: [KubeContext] = []
    var kubeconfigStatus: KubeconfigStatus?
    var explicitKubeconfigPath: String?
    var connectionState: WorkspaceConnectionState = .connecting
    var connectionDiagnostic: OperationalDiagnostic?
    var contextSelectionError: String?
    var namespaceDiagnostic: OperationalDiagnostic?
    var resourceListDiagnostic: OperationalDiagnostic?
    var watchDiagnostic: OperationalDiagnostic?
    var selectedResourceHydrationDiagnostic: OperationalDiagnostic?
    var isHydratingSelectedResource = false
    var eventsDiagnostic: OperationalDiagnostic?
    var metricsDiagnostic: OperationalDiagnostic?
    var logDiagnostic: OperationalDiagnostic?
    var execDiagnostic: String?
    var lastTriggeredJobName: String?
    var isLoadingLogs = false
    var rolloutHistory: RolloutHistory?
    var rolloutHistoryResourceID: ResourceSummary.ID?
    var isLoadingRolloutHistory = false
    var rolloutDiagnostic: OperationalDiagnostic?
    var rolloutRollbackDiagnostic: OperationalDiagnostic?
    var customNamespaces: [String] = []
    var accessCheckPrefill: AccessCheckPrefill?
    var namespaces: [String] = [NamespaceSelection.all]
    var discoveredResources: [ResourceType] = [] {
        didSet { rebuildPreferredResourceCache() }
    }
    var preferredResourceByName: [String: ResourceType] = [:]
    var discoveryWarnings: [String] = []
    var selectedContext: KubeContext?
    var selectedNamespace = NamespaceSelection.all {
        didSet {
            guard canPersistPreferences, oldValue != selectedNamespace else { return }
            defaults.set(selectedNamespace, forKey: "k9k.selectedNamespace")
        }
    }
    var favoriteNamespaces: [String] = [] {
        didSet {
            guard canPersistPreferences, oldValue != favoriteNamespaces else { return }
            defaults.set(favoriteNamespaces, forKey: "k9k.favoriteNamespaces")
        }
    }
    var selectedResourceType: ResourceType? {
        didSet {
            guard !isRestoringNavigation, oldValue != selectedResourceType, let selectedResourceType else { return }
            recordNavigation(to: selectedResourceType)
        }
    }
    var resources: [ResourceSummary] = []
    var visibleResources: [ResourceSummary] = []
    var loadedResourceCount = 0
    var remainingResourceCount: Int?
    var selectedResources = Set<ResourceSummary.ID>()
    var savedResourceQueries: [SavedResourceQuery] = []
    var searchText = "" {
        didSet { recomputeVisibleResources() }
    }
    var labelSelector = ""
    var fieldSelector = ""
    var selectorResourceTypeID: String?
    var errorMessage: String?
    var isLoading = false
    var workspaceTransitionDepth = 0
    /// Prevents SwiftUI `.onChange` observers on `selectedResourceType` and
    /// `selectedNamespace` from launching overlapping `loadResources()` calls
    /// while `connect`, `selectContext`, or multi-field navigation owns the transition.
    var isTransitioningWorkspace: Bool { workspaceTransitionDepth > 0 }
    /// Context switching has a separate lifecycle from ordinary resource
    /// loading. ClusterStore is MainActor-isolated but reentrant at awaits, so
    /// this gate keeps selections and kubeconfig reloads from interleaving.
    /// A selection made during a switch waits for it, and only the newest one
    /// still waiting then runs. A reload requested while the gate is held is ignored.
    var isSelectingContext = false
    var nextContextSelectionTicket = 0
    /// Tickets of selections waiting for the gate, oldest first. A cancelled
    /// caller removes only its own, so an earlier choice stays live.
    var waitingContextSelections: [Int] = []
    // A context picked around a reload came from a list that may no longer
    // describe the same clusters, so it is rejected rather than applied.
    var kubeconfigReloadCount = 0
    var isReloadingKubeconfig = false
    var isReadOnly = false {
        didSet {
            guard canPersistPreferences, oldValue != isReadOnly else { return }
            defaults.set(isReadOnly, forKey: "k9k.readOnly")
            CoreClient.setApplicationReadOnlyPolicy(isReadOnly)
            readOnlyPolicySyncTask?.cancel()
            readOnlyPolicySyncTask = Task { [weak self] in
                await self?.synchronizeReadOnlyPolicy()
            }
        }
    }
    var activeStreamID: String?
    var k9sAliases: [K9sAlias] = []
    var k9sConfig: K9sConfigSummary?
    var k9sConfigDocument: K9sConfigDocument?

    var events: [ClusterEvent] = []
    var logLines: [String] = []
    var droppedLogLineCount = 0
    var appendedLogLineCount = 0
    var pendingLogBatch: [String] = []
    var logFlushTask: Task<Void, Never>?
    var activeLogStreamID: String?
    var activeLogStreamCompleted = false
    var activePortForwards: [ActivePortForward] = []
    var activeExecStreamID: String?
    var activeExecSessions: [UUID: String] = [:]
    var execSessionDiagnostics: [UUID: String] = [:]
    var execAccess: AccessReview?
    var attachAccess: AccessReview?
    var debugAccess: AccessReview?
    var debugResult: PodDebugResult?
    var isCheckingExecAccess = false
    var manifestAccess: AccessReview?
    var isCheckingManifestAccess = false
    var resourceMetrics: ResourceMetrics?
    var isLoadingMetrics = false
    var pulseNodeMetrics: [ResourceMetrics] = []
    var pulsePodMetrics: [ResourceMetrics] = []
    var pulseMetricsUnavailableMessage: String?
    var pulseMetricsDiagnostics: [MetricsCollectionDiagnostic] = []
    var isLoadingPulseMetrics = false
    var pulseDrilldownTarget: PulseDrilldownTarget?
    var deleteAccess: AccessReview?
    var isCheckingDeleteAccess = false
    var scaleAccess: AccessReview?
    var isCheckingScaleAccess = false
    var restartAccess: AccessReview?
    var isCheckingRestartAccess = false
    var rollbackAccess: AccessReview?
    var isCheckingRollbackAccess = false
    var cronJobTriggerAccess: AccessReview?
    var nodePatchAccess: AccessReview?
    var nodeDrainAccess: AccessReview?
    var nodeShellAccess: AccessReview?
    var nodeDrainResult: NodeDrainResult?
    var relationshipGraph: RelationshipGraph?
    var isLoadingRelationships = false
    var deleteAccessGeneration = 0
    var scaleAccessGeneration = 0
    var restartAccessGeneration = 0
    var rollbackAccessGeneration = 0
    var cronJobTriggerAccessGeneration = 0
    var nodePatchAccessGeneration = 0
    var nodeDrainAccessGeneration = 0
    var nodeShellAccessGeneration = 0
    var execAccessGeneration = 0
    var attachAccessGeneration = 0
    var debugAccessGeneration = 0
    var manifestAccessGeneration = 0
    var hydrationGeneration = 0
    var eventsGeneration = 0
    var resourceMetricsGeneration = 0
    var rolloutHistoryGeneration = 0
    var logGeneration = 0
    var lastLogTarget: (resource: ResourceSummary, container: String, previous: Bool)?
    // XRay may refresh while an operator also presses Refresh. Only the most
    // recent request is allowed to replace the visible topology; a slow older
    // snapshot must not rewind the sheet after a newer cluster read finishes.
    var relationshipLoadGeneration = 0
    var terminalOutputSink: ((Data) -> Void)?
    var execOutputSinks: [UUID: (Data) -> Void] = [:]
    var terminalColumns = 120
    var terminalRows = 36
    var watchReconnectAttempts = 0
    var watchStartedAt: Date?
    var watchStabilityThreshold: TimeInterval = 5.0
    // Resource switches can overlap while a cluster is under load. Every list
    // and watch start carries this generation so a late Pod response can never
    // replace the table after the user has already selected Deployments.
    var resourceLoadGeneration = 0
    // Context changes invalidate every long-lived operation. This generation
    // also prevents an in-flight open/reconnect from attaching an old-cluster
    // session after the UI has already switched credentials.
    var contextGeneration = 0
    var contextSessionGeneration = 0
    var primaryWindowID: UUID?
    var activeSortOrder: [K9sColumnSortComparator] = []
    var resourceIndexByID: [ResourceSummary.ID: Int] = [:]
    let resourcePageLimit = 250
    var navigationHistoryByContext: [String: [ResourceNavigationEntry]] = [:]
    var navigationCursorByContext: [String: Int] = [:]
    var activeContextsVisitedInSession = Set<String>()
    var isRestoringNavigation = false
    let navigationHistoryDefaultsKey = "k9k.resourceNavigationHistory.v1"
    let navigationHistoryLimit = 30
    let savedResourceQueriesDefaultsKey = "k9k.savedResourceQueries.v1"
    let savedResourceQueriesLimit = 100
    let maximumPortForwardReconnectAttempts = 3
    var portForwardReconnectRequests: [ActivePortForward.ID: PortForwardReconnectRequest] = [:]
    var portForwardReconnectTasks: [ActivePortForward.ID: Task<Void, Never>] = [:]
    // Decides which reconnect attempt may attach to a forward. A superseded
    // attempt (Retry Now, Stop, context switch) still settles, and its late
    // stream is cancelled rather than abandoned with the local port bound.
    let portForwardAttempts = PortForwardAttemptCoordinator<ActivePortForward.ID, PortForwardSession>()
    var portForwardFailureMessages: [String: String] = [:]
    let maximumLogLines = 10_000

    let client = CoreClient()

    init(
        configuration: AppRuntimeConfiguration = .fromProcess(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.runtimeConfiguration = configuration
        self.defaults = configuration.makeUserDefaults()
        self.selectedNamespace = defaults.string(forKey: "k9k.selectedNamespace") ?? NamespaceSelection.all
        self.favoriteNamespaces = defaults.stringArray(forKey: "k9k.favoriteNamespaces") ?? []
        self.isReadOnly = configuration.initialReadOnlyOverride ?? defaults.bool(forKey: "k9k.readOnly")
        self.isInitializing = false

        // Publish disposable-only, isolated preferences, and initial read-only
        // policies before any of this store's or a secondary sheet's CoreClient
        // or preference helper can launch.
        AppRuntimeConfiguration.setActivePreferences(defaults)
        CoreClient.setApplicationDisposableOnly(configuration.isDisposableOnly)
        CoreClient.setApplicationReadOnlyPolicy(isReadOnly)
        client.onEvent = { [weak self] envelope in self?.apply(event: envelope) }
        terminationObserver.observe(
            notificationCenter: notificationCenter,
            name: NSApplication.willTerminateNotification
        ) { [weak self] in
            self?.shutdown()
        }
        loadNavigationHistory()
        loadSavedResourceQueries()
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true

        terminationObserver.invalidate()

        readOnlyPolicySyncTask?.cancel()
        readOnlyPolicySyncTask = nil
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        watchHydrationTask?.cancel()
        watchHydrationTask = nil
        watchCoalesceTask?.cancel()
        watchCoalesceTask = nil
        logFlushTask?.cancel()
        logFlushTask = nil
        pendingLogBatch.removeAll()
        appendedLogLineCount = 0
        portForwardReconnectTasks.values.forEach { $0.cancel() }
        portForwardReconnectTasks.removeAll()
        portForwardAttempts.relinquishAll()
        portForwardReconnectRequests.removeAll()
        portForwardFailureMessages.removeAll()
        activePortForwards.removeAll()

        contextGeneration &+= 1
        resourceLoadGeneration &+= 1
        activeStreamID = nil
        watchStartedAt = nil
        activeLogStreamID = nil
        activeLogStreamCompleted = false
        activeExecStreamID = nil
        activeExecSessions.removeAll()
        execSessionDiagnostics.removeAll()
        execOutputSinks.removeAll()
        client.onEvent = nil
        invalidateSelectionAndBackgroundWork()

        client.stop()

        if runtimeConfiguration.isDisposableOnly {
            AppRuntimeConfiguration.sealActivePreferencesIfMatching(defaults)
            runtimeConfiguration.cleanupEphemeralDefaults(isolatedDefaults: defaults)
        }
    }

    /// O(1) lookup backed by `resourceIndexByID`.
    func resource(for id: ResourceSummary.ID?) -> ResourceSummary? {
        guard let id,
              let index = resourceIndexByID[id],
              resources.indices.contains(index),
              resources[index].id == id else { return nil }
        return resources[index]
    }

    func matchesSearchQuery(_ resource: ResourceSummary, query: String) -> Bool {
        resource.name.lowercased().contains(query) ||
            resource.kind.lowercased().contains(query) ||
            resource.namespace?.lowercased().contains(query) == true ||
            resource.status.lowercased().contains(query)
    }

    /// Cache search results when input changes instead of filtering the full
    /// live table on every SwiftUI body evaluation.
    func recomputeVisibleResources() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            visibleResources = resources
            return
        }
        visibleResources = resources.filter { matchesSearchQuery($0, query: query) }
    }

    func operationParameters(type: ResourceType, resource: ResourceSummary, additional: [String: JSONValue] = [:]) -> JSONValue {
        var values = type.requestParameters.objectValue ?? [:]
        values["namespace"] = .string(resource.namespace ?? "")
        values["name"] = .string(resource.name)
        additional.forEach { values[$0.key] = $0.value }
        return .object(values)
    }

    func apply(event: CoreEnvelope) {
        guard !isShutDown && !Task.isCancelled else { return }
        if handleExecEvent(event) { return }
        if handleLogEvent(event) { return }
        if handlePortForwardEvent(event) { return }
        handleWatchEvent(event)
    }

    func decode<T: Decodable>(_ value: JSONValue?, as type: T.Type) throws -> T {
        guard let value else { throw CoreError(code: "emptyResponse", message: "The helper returned no data.") }
        return try JSONDecoder.k9k.decode(T.self, from: JSONEncoder().encode(value))
    }

    func decodeArray<T: Decodable>(_ value: JSONValue?, as type: T.Type) throws -> [T] {
        try decode(value, as: [T].self)
    }
}
