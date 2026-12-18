import Foundation

/// End-to-end Swift behavioral suite exercising real `ClusterStore` +
/// `CoreClient` + real `k9k-core` against synthetic kubeconfigs and a local
/// loopback TLS fake Kubernetes API server inside an isolated HOME under
/// explicit disposable-only configuration (never touching `UserDefaults.standard`
/// or `$HOME/.kube/config`).
@main
struct OnboardingRecoveryTests {
    static func main() async throws {
        guard let serverURL = ProcessInfo.processInfo.environment["K9K_TEST_SERVER_URL"], !serverURL.isEmpty else {
            fatalError("K9K_TEST_SERVER_URL is required")
        }
        guard let scratchPath = ProcessInfo.processInfo.environment["K9K_TEST_SCRATCH"], !scratchPath.isEmpty else {
            fatalError("K9K_TEST_SCRATCH is required")
        }
        let scratch = URL(fileURLWithPath: scratchPath, isDirectory: true)
        let unreachableURL = ProcessInfo.processInfo.environment["K9K_TEST_UNREACHABLE_URL"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? "https://127.0.0.1:1"
        try await runAll(serverURL: serverURL, unreachableURL: unreachableURL, scratch: scratch)
        print("OnboardingRecoveryTests passed")
    }

    @MainActor
    private static func assertReadOnlyBlocked(_ client: CoreClient, operation: String, parameters: JSONValue) async throws {
        do {
            _ = try await client.request(operation, parameters: parameters)
            fatalError("expected \(operation) to throw CoreError(code: \"read_only\") while read-only mode is active")
        } catch let error as CoreError {
            precondition(
                error.code == "read_only",
                "expected read_only error code for \(operation), got \(error.code): \(error.message)"
            )
        }
    }

    @MainActor
    private static func runAll(serverURL: String, unreachableURL: String, scratch: URL) async throws {
        // Pure model unit assertions first.
        precondition(NamespaceValidator.isValidDNS1123Label("team-a"), "valid DNS-1123 label rejected")
        precondition(NamespaceValidator.isValidDNS1123Label("k9k-fixtures"), "valid DNS-1123 label rejected")
        precondition(!NamespaceValidator.isValidDNS1123Label("Team_A"), "uppercase/underscore namespace accepted")
        precondition(!NamespaceValidator.isValidDNS1123Label("-bad"), "leading hyphen namespace accepted")
        precondition(!NamespaceValidator.isValidDNS1123Label(""), "empty namespace accepted")

        let emptyPath = scratch.appendingPathComponent("empty.yaml")
        try "apiVersion: v1\nkind: Config\ncontexts: []\n".write(to: emptyPath, atomically: true, encoding: .utf8)

        let invalidPath = scratch.appendingPathComponent("invalid.yaml")
        try "apiVersion: v1\nclusters:\n  - [unterminated\n".write(to: invalidPath, atomically: true, encoding: .utf8)

        let externalClusterPath = scratch.appendingPathComponent("external-prod.yaml")
        let externalClusterYAML = """
        apiVersion: v1
        kind: Config
        current-context: prod-external
        clusters:
          - name: prod-external
            cluster:
              server: https://api.prod.example.com:6443
        users:
          - name: prod-user
            user:
              token: synthetic-token
        contexts:
          - name: prod-external
            context:
              cluster: prod-external
              user: prod-user
        """
        try externalClusterYAML.write(to: externalClusterPath, atomically: true, encoding: .utf8)

        let brokenCurrentPath = scratch.appendingPathComponent("broken-current.yaml")
        let brokenCurrentYAML = """
        apiVersion: v1
        kind: Config
        current-context: broken-ref
        clusters: []
        users: []
        contexts:
          - name: broken-ref
            context:
              cluster: missing-cluster
              user: missing-user
              namespace: team-a
        """
        try brokenCurrentYAML.write(to: brokenCurrentPath, atomically: true, encoding: .utf8)

        let multiPersonaPath = scratch.appendingPathComponent("multi-persona.yaml")
        let multiPersonaYAML = """
        apiVersion: v1
        kind: Config
        current-context: ""
        clusters:
          - name: local-fake
            cluster:
              server: \(serverURL)
              insecure-skip-tls-verify: true
          - name: unreachable-cluster
            cluster:
              server: \(unreachableURL)
              insecure-skip-tls-verify: true
        users:
          - name: restricted-user
            user:
              token: restricted-token
          - name: rollout-get-denied-user
            user:
              token: rollout-get-denied-token
          - name: admin-user
            user:
              token: admin-token
          - name: expired-user
            user:
              token: expired-token
          - name: blocked-plugin-user
            user:
              exec:
                apiVersion: client.authentication.k8s.io/v1
                command: ./missing-test-credential-plugin
                interactiveMode: Never
          - name: flaky-user
            user:
              token: flaky-token-recovery
        contexts:
          - name: restricted
            context:
              cluster: local-fake
              user: restricted-user
              namespace: team-a
          - name: rollout-get-denied
            context:
              cluster: local-fake
              user: rollout-get-denied-user
              namespace: team-a
          - name: admin
            context:
              cluster: local-fake
              user: admin-user
              namespace: team-a
          - name: expired
            context:
              cluster: local-fake
              user: expired-user
              namespace: team-a
          - name: unreachable
            context:
              cluster: unreachable-cluster
              user: admin-user
              namespace: team-a
          - name: blocked-plugin
            context:
              cluster: local-fake
              user: blocked-plugin-user
              namespace: team-a
          - name: flaky
            context:
              cluster: local-fake
              user: flaky-user
              namespace: team-a
          - name: broken-ref
            context:
              cluster: missing-cluster
              user: missing-user
              namespace: team-a
        """
        try multiPersonaYAML.write(to: multiPersonaPath, atomically: true, encoding: .utf8)

        // Create a symlink outside ~/.kube pointing into isolated HOME/.kube/config
        // to prove disposable-only mode rejects symlink aliasing too.
        let isoHome = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let decoyUserKubePath = URL(fileURLWithPath: isoHome).appendingPathComponent(".kube/config").path
        let symlinkToDecoy = scratch.appendingPathComponent("aliased-decoy.yaml")
        try? FileManager.default.removeItem(at: symlinkToDecoy)
        try FileManager.default.createSymbolicLink(atPath: symlinkToDecoy.path, withDestinationPath: decoyUserKubePath)

        // Record UserDefaults.standard baseline so we verify disposable mode never writes to it.
        let sentinelKey = "k9k.selectedNamespace"
        let scanPrefKey = "k9k.imageScanConfiguration.v1"
        let standardBefore = UserDefaults.standard.object(forKey: sentinelKey) as? String
        let standardScanBefore = UserDefaults.standard.data(forKey: scanPrefKey)

        let config = AppRuntimeConfiguration.disposable(initialReadOnly: false)
        precondition(!config.isPathPermitted(decoyUserKubePath, homeDirectory: isoHome), "disposable config must reject HOME/.kube/config")
        precondition(!config.isPathPermitted(symlinkToDecoy.path, homeDirectory: isoHome), "disposable config must reject symlink into HOME/.kube")
        precondition(config.isPathPermitted(multiPersonaPath.path, homeDirectory: isoHome), "disposable config must permit scratch path")

        let store = ClusterStore(configuration: config)
        defer { store.shutdown() }

        // 1. First-run missing kubeconfig (true from-empty disposable startup, even though isolated HOME/.kube/config has a decoy!)
        await store.connect()
        precondition(store.isDisposableOnly, "store must report disposable-only session")
        precondition(store.connectionState == .needsKubeconfig, "expected .needsKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "missing", "expected missing kubeconfig status, got \(String(describing: store.kubeconfigStatus))")
        precondition(store.kubeconfigStatus?.source == "disposable", "expected disposable source on empty KUBECONFIG, got \(String(describing: store.kubeconfigStatus?.source))")
        precondition(store.kubeconfigStatus?.paths.isEmpty == true, "expected empty paths for initial disposable startup, got \(String(describing: store.kubeconfigStatus?.paths))")
        precondition(
            store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "disposable_kubeconfig_required" }) == true,
            "expected disposable_kubeconfig_required diagnostic, got \(String(describing: store.kubeconfigStatus?.diagnostics))"
        )
        precondition(store.selectedContext == nil, "missing kubeconfig must not set selectedContext")
        precondition(store.contexts.isEmpty, "missing explicit KUBECONFIG must never fall back to HOME/.kube/config")
        precondition(store.errorMessage == nil, "first-run missing kubeconfig must render inline, not modal alert: \(String(describing: store.errorMessage))")

        // Disposable-only guard must refuse useDefault and ~/.kube paths cleanly inline.
        await store.reloadKubeconfig(useDefault: true)
        precondition(store.contextSelectionError != nil, "useDefault in disposable mode must produce inline notice")
        precondition(store.connectionState == .needsKubeconfig, "rejected useDefault must keep disconnected state")

        await store.reloadKubeconfig(path: decoyUserKubePath)
        precondition(store.contextSelectionError != nil, "HOME/.kube/config must be rejected in disposable mode")
        await store.reloadKubeconfig(path: symlinkToDecoy.path)
        precondition(store.contextSelectionError != nil, "symlink to HOME/.kube/config must be rejected in disposable mode")

        // Missing explicit kubeconfig path reports source="explicit" + kubeconfig_missing.
        let missingExplicitPath = scratch.appendingPathComponent("missing-explicit.yaml")
        await store.reloadKubeconfig(path: missingExplicitPath.path)
        precondition(store.connectionState == .needsKubeconfig, "missing explicit kubeconfig must stay .needsKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "missing", "expected missing state for missing explicit kubeconfig")
        precondition(store.kubeconfigStatus?.source == "explicit", "expected explicit source, got \(String(describing: store.kubeconfigStatus?.source))")
        precondition(
            store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "kubeconfig_missing" }) == true,
            "expected kubeconfig_missing diagnostic, got \(String(describing: store.kubeconfigStatus?.diagnostics))"
        )
        precondition(store.selectedContext == nil && store.contexts.isEmpty && store.errorMessage == nil, "missing explicit kubeconfig must stay cleanly disconnected inline")

        // Valid kubeconfig with zero contexts reports state="empty" + kubeconfig_empty.
        await store.reloadKubeconfig(path: emptyPath.path)
        precondition(store.connectionState == .needsKubeconfig, "empty kubeconfig must stay .needsKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "empty", "expected empty state, got \(String(describing: store.kubeconfigStatus?.state))")
        precondition(store.contexts.isEmpty, "empty kubeconfig must list zero contexts")
        precondition(
            store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "kubeconfig_empty" }) == true,
            "expected kubeconfig_empty diagnostic, got \(String(describing: store.kubeconfigStatus?.diagnostics))"
        )
        precondition(store.errorMessage == nil, "empty kubeconfig must render inline without modal alert")

        // 2. Malformed YAML kubeconfig
        await store.reloadKubeconfig(path: invalidPath.path)
        precondition(store.connectionState == .invalidKubeconfig, "expected .invalidKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "invalid", "expected invalid status")
        precondition(store.kubeconfigStatus?.diagnostics.isEmpty == false, "invalid kubeconfig must carry diagnostics")
        precondition(store.selectedContext == nil, "invalid kubeconfig must keep selectedContext nil")

        // 2b. External (non-loopback) cluster must be blocked before any connection attempt in disposable-only mode
        await store.reloadKubeconfig(path: externalClusterPath.path)
        precondition(store.connectionState == .invalidContext, "external cluster in disposable mode must be blocked as .invalidContext, got \(store.connectionState)")
        precondition(store.selectedContext == nil, "blocked external cluster must not select a context")
        precondition(
            store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "disposable_policy_blocked" }) == true,
            "blocked external cluster must emit disposable_policy_blocked diagnostic, got \(String(describing: store.kubeconfigStatus?.diagnostics))"
        )
        if let prodExternal = store.contexts.first(where: { $0.name == "prod-external" }) {
            let externalInspection = await store.inspectKubeconfigContext(prodExternal)
            precondition(externalInspection?.hasErrors == true, "inspectKubeconfigContext must report error for blocked external context")
            precondition(
                externalInspection?.diagnostics.contains(where: { $0.code == "disposable_policy_blocked" }) == true,
                "inspectKubeconfigContext for blocked external context must emit disposable_policy_blocked, got \(String(describing: externalInspection?.diagnostics))"
            )
            await store.selectContext(prodExternal)
            precondition(store.connectionState != .ready && store.selectedContext == nil, "explicitly selecting external context must stay disconnected")
            precondition(store.contextSelectionError != nil, "selecting external context must surface inline error")
        } else {
            fatalError("expected prod-external context entry in parsed kubeconfig")
        }

        // 2c. Broken current-context referencing missing cluster & user
        await store.reloadKubeconfig(path: brokenCurrentPath.path)
        precondition(store.connectionState == .invalidContext, "broken current-context must report .invalidContext, got \(store.connectionState)")
        precondition(store.selectedContext == nil, "broken current-context must keep selectedContext nil")
        guard let brokenCurrentRef = store.contexts.first(where: { $0.name == "broken-ref" }) else {
            fatalError("expected broken-ref entry in broken-current.yaml")
        }
        let brokenInspection = await store.inspectKubeconfigContext(brokenCurrentRef)
        precondition(brokenInspection?.cluster.exists == false, "broken-ref inspection must report missing cluster")
        precondition(brokenInspection?.authInfo.exists == false, "broken-ref inspection must report missing user")
        precondition(
            brokenInspection?.diagnostics.contains(where: { $0.code == "cluster_reference_missing" }) == true,
            "broken-ref inspection must include cluster_reference_missing"
        )
        precondition(
            brokenInspection?.diagnostics.contains(where: { $0.code == "auth_reference_missing" }) == true,
            "broken-ref inspection must include auth_reference_missing"
        )
        precondition(store.errorMessage == nil, "broken-current inspection must stay inline without modal alert")

        // 3. Unset current-context with selectable contexts
        await store.reloadKubeconfig(path: multiPersonaPath.path)
        precondition(store.connectionState == .needsContextSelection, "expected .needsContextSelection, got \(store.connectionState)")
        precondition(store.contexts.count == 8, "expected 8 synthetic contexts, got \(store.contexts.count)")
        precondition(store.selectedContext == nil, "unset current-context must not falsely select contexts.first")

        // Attempting to connect to broken-ref from onboarding surfaces inline contextSelectionError (no modal alert!).
        guard let brokenRef = store.contexts.first(where: { $0.name == "broken-ref" }),
              let blockedPlugin = store.contexts.first(where: { $0.name == "blocked-plugin" }),
              let restricted = store.contexts.first(where: { $0.name == "restricted" }),
              let rolloutGetDenied = store.contexts.first(where: { $0.name == "rollout-get-denied" }),
              let expired = store.contexts.first(where: { $0.name == "expired" }),
              let unreachable = store.contexts.first(where: { $0.name == "unreachable" }),
              let flaky = store.contexts.first(where: { $0.name == "flaky" }),
              let admin = store.contexts.first(where: { $0.name == "admin" }) else {
            fatalError("expected broken-ref, blocked-plugin, restricted, rollout-get-denied, expired, unreachable, flaky, and admin contexts")
        }
        await store.selectContext(brokenRef)
        precondition(store.connectionState == .needsContextSelection, "broken-ref selection from onboarding must stay on onboarding, got \(store.connectionState)")
        precondition(store.contextSelectionError != nil, "broken-ref failure must populate inline contextSelectionError")
        precondition(store.errorMessage == nil, "broken-ref failure on onboarding must not raise modal errorMessage")

        // Even for a loopback cluster, disposable sessions must reject exec credentials
        // before invoking a plugin. A missing executable error would be a different failure.
        let pluginDenial = "disposable-only mode prohibits exec authentication plugins"
        await store.selectContext(blockedPlugin)
        precondition(store.connectionState == .needsContextSelection && store.selectedContext == nil)
        precondition(store.contextSelectionError?.contains(pluginDenial) == true, "explain the disposable restriction inline")
        precondition(store.errorMessage == nil, "onboarding selection failure must not open a modal")

        // 4. Enable Read-Only mode BEFORE selecting restricted context (must remain allowed!)
        store.isReadOnly = true
        await store.selectContext(restricted)
        precondition(store.connectionState == .ready, "restricted context should connect in read-only mode, got \(store.connectionState)")
        precondition(store.contextSelectionError == nil, "successful context selection must clear contextSelectionError")
        precondition(store.selectedContext?.name == "restricted", "active context mismatch")
        precondition(store.namespaceDiagnostic?.category == .forbidden, "expected forbidden namespaceDiagnostic")
        precondition(store.errorMessage == nil, "namespace list 403 must be inline, not modal: \(String(describing: store.errorMessage))")
        precondition(store.selectedNamespace == "team-a", "must auto-select context default namespace team-a, got \(store.selectedNamespace)")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "initial restricted connect must land on v1/pods, got \(String(describing: store.selectedResourceType?.gvr))")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "initial restricted entry 0 must disable Back and Forward")
        precondition(store.recentResourceNavigation.count == 1, "expected 1 seeded navigation entry in restricted, got \(store.recentResourceNavigation)")
        precondition(
            store.recentResourceNavigation.first?.contextName == "restricted" &&
                store.recentResourceNavigation.first?.resourceTypeID == store.selectedResourceType?.id &&
                store.recentResourceNavigation.first?.namespace == "team-a",
            "initial restricted entry 0 must record v1/pods in settled team-a namespace, got \(String(describing: store.recentResourceNavigation.first))"
        )
        precondition(store.resources.contains(where: { $0.name == "web-0" }), "pods in team-a must load for restricted persona")
        precondition(store.watchDiagnostic?.category == .forbidden, "watch 403 must populate inline watchDiagnostic")

        // Cluster-wide Pods list hits 403 and suggests switching to team-a.
        store.selectedNamespace = "All Namespaces"
        await store.loadResources()
        precondition(store.resourceListDiagnostic?.category == .forbidden, "expected forbidden resourceListDiagnostic")
        precondition(store.resourceListDiagnostic?.suggestedNamespace == "team-a", "expected team-a suggestedNamespace")
        precondition(store.resourceListDiagnostic?.accessCheckPrefill?.gvr == "v1/pods", "expected v1/pods prefill")
        precondition(store.resourceListDiagnostic?.accessCheckPrefill?.verb == "list", "expected list verb prefill")

        // Recover via custom namespace selection (and verify invalid label rejection).
        precondition(!store.addCustomNamespace("INVALID_NS"), "invalid namespace must be rejected")
        store.errorMessage = nil
        precondition(store.addCustomNamespace("team-a"), "valid custom namespace must be accepted")
        await store.loadResources()
        precondition(store.resourceListDiagnostic == nil, "resourceListDiagnostic must clear after recovering to team-a")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "probing 403 All Namespaces and recovering must not pollute Back/Forward history")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.namespace == "team-a" &&
                !store.recentResourceNavigation.contains(where: { $0.namespace == "All Namespaces" }),
            "history must remain clean on team-a after 403 recovery, got \(store.recentResourceNavigation)"
        )
        guard let pod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected pod web-0 in team-a")
        }

        // Plant context-local filter/selector/custom-namespace state to verify context switch clears them!
        store.searchText = "web"
        store.labelSelector = "app=web"
        store.fieldSelector = "status.phase=Running"
        _ = store.addCustomNamespace("extra-ns")
        store.selectedNamespace = "team-a"
        await store.loadResources()

        // 5. Inspector permission recovery (get, events, metrics)
        store.selectedResources = [pod.id]
        await store.loadSelectedResourceSummary(for: pod.id)
        precondition(!store.isHydratingSelectedResource, "hydration loading state must settle after failure")
        precondition(store.selectedResourceHydrationDiagnostic?.category == .forbidden, "expected forbidden hydration diagnostic")
        precondition(store.selectedResourceHydrationDiagnostic?.accessCheckPrefill?.verb == "get", "expected get prefill")
        precondition(store.metricsDiagnostic?.category == .forbidden, "expected forbidden metrics diagnostic")
        precondition(store.errorMessage == nil, "inspector 403s must not raise modal alert")

        let keepPollingEvents = await store.loadEvents(for: pod)
        precondition(!keepPollingEvents, "forbidden events must stop 5s polling loop")
        precondition(store.eventsDiagnostic?.category == .forbidden, "expected forbidden events diagnostic")
        precondition(store.eventsDiagnostic?.accessCheckPrefill?.gvr == "v1/events", "expected v1/events prefill")

        // 6. Logs permission recovery
        await store.openLogs(for: pod, container: "web", previous: false, timestamps: true, follow: false)
        precondition(store.logDiagnostic?.category == .forbidden, "expected forbidden logDiagnostic")
        precondition(store.logDiagnostic?.accessCheckPrefill?.subresource == "log", "expected pods/log prefill")
        precondition(store.errorMessage == nil, "log open 403 must stay inline in log sheet")

        // 7. Rollout history permission recovery
        guard let deploymentsType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/deployments" }) else {
            fatalError("expected apps/v1/deployments in discovery")
        }
        await store.selectResourceType(deploymentsType)
        await store.loadResources()
        precondition(store.canNavigateBack && !store.canNavigateForward, "Pod -> Deployment in restricted must enable Back only")
        precondition(
            store.recentResourceNavigation.count == 2 &&
                store.recentResourceNavigation.allSatisfy { $0.contextName == "restricted" },
            "expected 2 restricted navigation entries, got \(store.recentResourceNavigation)"
        )
        await store.navigateBack()
        precondition(
            store.selectedResourceType?.gvr == "v1/pods" && store.selectedNamespace == "team-a",
            "navigateBack in restricted must restore v1/pods in team-a, got \(String(describing: store.selectedResourceType?.gvr)) in \(store.selectedNamespace)"
        )
        precondition(!store.canNavigateBack && store.canNavigateForward, "navigateBack to entry 0 must enable Forward and disable Back")
        await store.navigateForward()
        precondition(
            store.selectedResourceType?.gvr == "apps/v1/deployments" && store.selectedNamespace == "team-a",
            "navigateForward in restricted must restore apps/v1/deployments in team-a, got \(String(describing: store.selectedResourceType?.gvr)) in \(store.selectedNamespace)"
        )
        precondition(store.canNavigateBack && !store.canNavigateForward, "navigateForward to latest entry must enable Back and disable Forward")
        guard let deployment = store.resources.first(where: { $0.name == "web" }) else {
            fatalError("expected deployment web in team-a")
        }
        await store.loadRolloutHistory(for: deployment, type: deploymentsType)
        precondition(store.rolloutDiagnostic?.category == .forbidden, "expected forbidden rolloutDiagnostic")
        precondition(store.rolloutDiagnostic?.accessCheckPrefill?.gvr == "apps/v1/replicasets", "expected apps/v1/replicasets prefill, got \(String(describing: store.rolloutDiagnostic?.accessCheckPrefill))")

        // 8. Authentication failure (401 Unauthorized) recovery
        await store.selectContext(expired)
        precondition(store.connectionState == .authenticationFailed, "expected .authenticationFailed for expired token, got \(store.connectionState)")
        precondition(store.connectionDiagnostic?.category == .unauthorized, "expected unauthorized connectionDiagnostic")
        // Verify context switch cleared stale per-context filters, custom namespaces, and diagnostics!
        precondition(store.searchText.isEmpty && store.labelSelector.isEmpty && store.fieldSelector.isEmpty, "context switch must clear search and selectors")
        precondition(store.customNamespaces.isEmpty, "context switch must clear customNamespaces")
        precondition(store.logDiagnostic == nil && store.rolloutDiagnostic == nil && store.eventsDiagnostic == nil, "context switch must clear old diagnostics")
        precondition(!store.canNavigateBack && !store.canNavigateForward && store.recentResourceNavigation.isEmpty, "expired context must expose no navigation history")

        // 7b. Rollout history GET deployments/web 403 attribution (distinct from list replicasets 403)
        await store.selectContext(rolloutGetDenied)
        precondition(store.connectionState == .ready, "rollout-get-denied context should connect, got \(store.connectionState)")
        guard let rolloutDeploymentsType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/deployments" }) else {
            fatalError("expected apps/v1/deployments in rollout-get-denied discovery")
        }
        await store.selectResourceType(rolloutDeploymentsType)
        await store.loadResources()
        guard let rolloutDep = store.resources.first(where: { $0.name == "web" }) else {
            fatalError("expected deployment web in team-a for rollout-get-denied")
        }
        await store.loadRolloutHistory(for: rolloutDep, type: rolloutDeploymentsType)
        precondition(store.rolloutDiagnostic?.category == .forbidden, "expected forbidden rolloutDiagnostic for GET deployments/web 403")
        precondition(store.rolloutDiagnostic?.accessCheckPrefill?.gvr == "apps/v1/deployments", "expected apps/v1/deployments prefill, got \(String(describing: store.rolloutDiagnostic?.accessCheckPrefill))")
        precondition(store.rolloutDiagnostic?.accessCheckPrefill?.verb == "get", "expected get verb prefill, got \(String(describing: store.rolloutDiagnostic?.accessCheckPrefill))")
        precondition(store.rolloutDiagnostic?.accessCheckPrefill?.name == "web", "expected web name prefill, got \(String(describing: store.rolloutDiagnostic?.accessCheckPrefill))")

        // 8b. Unreachable ECONNREFUSED + full transient 503 retry recovery across every operational surface
        await store.selectContext(unreachable)
        precondition(store.connectionState == .unreachable, "expected .unreachable for refused loopback port, got \(store.connectionState)")
        precondition(store.connectionDiagnostic?.category == .unreachable, "expected .unreachable category, got \(String(describing: store.connectionDiagnostic))")
        precondition(store.connectionDiagnostic?.canRetry == true, "unreachable diagnostic must offer retry")
        precondition(store.errorMessage == nil, "unreachable discovery failure must stay inline without modal alert")
        precondition(!store.canNavigateBack && !store.canNavigateForward && store.recentResourceNavigation.isEmpty, "unreachable context must expose no navigation history")

        await store.selectContext(flaky)
        precondition(store.connectionState == .unreachable, "discovery 503 must map to .unreachable, got \(store.connectionState)")
        precondition(store.connectionDiagnostic?.category == .unavailable, "discovery 503 must classify as .unavailable, got \(String(describing: store.connectionDiagnostic))")
        precondition(store.selectedContext?.name == "flaky", "flaky context should stay selected across discovery 503")
        precondition(!store.canNavigateBack && !store.canNavigateForward && store.recentResourceNavigation.isEmpty, "pre-recovery flaky context must expose no navigation history")

        // Retry discovery via reloadKubeconfig() -> recovers to .ready, then initial pods-list hits 503.
        await store.reloadKubeconfig()
        precondition(store.connectionState == .ready, "retry reloadKubeconfig must recover flaky discovery to .ready, got \(store.connectionState)")
        precondition(store.connectionDiagnostic == nil, "connectionDiagnostic must clear after discovery recovery")
        precondition(store.selectedContext?.name == "flaky", "selectedContext must stay flaky after reloadKubeconfig")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "recovered flaky context must land on v1/pods, got \(String(describing: store.selectedResourceType?.gvr))")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "recovered flaky entry 0 must disable Back and Forward")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "flaky" &&
                store.recentResourceNavigation.first?.resourceTypeID == store.selectedResourceType?.id &&
                store.recentResourceNavigation.first?.namespace == "team-a",
            "same-file reloadKubeconfig recovery must seed flaky entry 0 cleanly, got \(store.recentResourceNavigation)"
        )
        precondition(store.resourceListDiagnostic?.category == .unavailable, "initial pods-list 503 must classify as .unavailable, got \(String(describing: store.resourceListDiagnostic))")

        // Retry list -> web-0 loads, then initial pods-watch hits 503.
        await store.loadResources()
        precondition(store.resourceListDiagnostic == nil, "resourceListDiagnostic must clear on retry")
        precondition(store.resources.contains(where: { $0.name == "web-0" }), "expected web-0 after pods-list retry")
        precondition(store.watchDiagnostic?.category == .unavailable, "initial pods-watch 503 must classify as .unavailable, got \(String(describing: store.watchDiagnostic))")

        // Retry watch -> watchDiagnostic clears cleanly.
        await store.loadResources()
        precondition(store.watchDiagnostic == nil, "watchDiagnostic must clear after pods-watch retry")
        guard let flakyPod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected pod web-0 on flaky persona")
        }

        // Hydration 503 -> retrySelectedResourceHydration() recovers raw object.
        store.selectedResources = [flakyPod.id]
        await store.loadSelectedResourceSummary(for: flakyPod.id)
        precondition(!store.isHydratingSelectedResource, "hydration must settle after 503")
        precondition(store.selectedResourceHydrationDiagnostic?.category == .unavailable, "pod-get 503 must classify as .unavailable, got \(String(describing: store.selectedResourceHydrationDiagnostic))")
        await store.retrySelectedResourceHydration()
        precondition(store.selectedResourceHydrationDiagnostic == nil, "hydration diagnostic must clear on retry")
        precondition(store.resource(for: flakyPod.id)?.raw != nil, "flaky pod raw object must be hydrated after retry")

        // Events 503 preserves polling (returns true) -> retry succeeds with 1 event.
        let flakyEventsPollOnError = await store.loadEvents(for: flakyPod)
        precondition(flakyEventsPollOnError, "transient 503 events failure must keep polling enabled")
        precondition(store.eventsDiagnostic?.category == .unavailable, "events 503 must classify as .unavailable, got \(String(describing: store.eventsDiagnostic))")
        let flakyEventsPollOnRetry = await store.loadEvents(for: flakyPod)
        precondition(flakyEventsPollOnRetry, "events retry must succeed and keep polling enabled")
        precondition(store.eventsDiagnostic == nil && store.events.count == 1, "events retry must clear diagnostic and load 1 event")

        // Logs 503 -> retry streams 2 lines cleanly.
        await store.openLogs(for: flakyPod, container: "web", previous: false, timestamps: true, follow: false)
        precondition(store.logDiagnostic?.category == .unavailable, "logs 503 must classify as .unavailable, got \(String(describing: store.logDiagnostic))")
        await store.openLogs(for: flakyPod, container: "web", previous: false, timestamps: true, follow: false)
        for _ in 0..<40 where store.logLines.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(store.logDiagnostic == nil, "logs retry must clear logDiagnostic")
        precondition(store.logLines.count == 2, "expected 2 streamed log lines after retry, got \(store.logLines)")
        await store.closeLogs()

        // Rollout history 503 -> retry loads 2 revisions (1 active + 1 inactive rollback-eligible).
        guard let flakyDeploymentsType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/deployments" }) else {
            fatalError("expected apps/v1/deployments on flaky persona")
        }
        await store.selectResourceType(flakyDeploymentsType)
        await store.loadResources()
        guard let flakyDep = store.resources.first(where: { $0.name == "web" }) else {
            fatalError("expected deployment web on flaky persona")
        }
        await store.loadRolloutHistory(for: flakyDep, type: flakyDeploymentsType)
        precondition(store.rolloutDiagnostic?.category == .unavailable, "rollout replicasets 503 must classify as .unavailable, got \(String(describing: store.rolloutDiagnostic))")
        await store.loadRolloutHistory(for: flakyDep, type: flakyDeploymentsType)
        precondition(store.rolloutDiagnostic == nil, "rollout retry must clear rolloutDiagnostic")
        guard let flakyHistory = store.rolloutHistory,
              flakyHistory.revisions.count == 2,
              flakyHistory.revisions.filter(\.active).count == 1,
              flakyHistory.revisions.filter({ !$0.active && $0.rollbackEligible }).count == 1 else {
            fatalError("expected 2 revisions (1 active + 1 inactive rollback-eligible) after flaky retry, got \(String(describing: store.rolloutHistory))")
        }

        // 9. Switch to admin persona while still in Read-Only mode -> full recovery!
        await store.selectContext(admin)
        precondition(store.connectionState == .ready, "admin context should connect")
        precondition(store.namespaceDiagnostic == nil, "admin should list namespaces cleanly")
        precondition(store.namespaces.contains("team-a") && store.namespaces.contains("default"), "expected admin namespaces")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "first switch from flaky (Deployment) to admin must land on v1/pods, got \(String(describing: store.selectedResourceType?.gvr))")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "fresh admin context must disable Back and Forward")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "admin" &&
                store.recentResourceNavigation.first?.resourceTypeID == store.selectedResourceType?.id &&
                store.recentResourceNavigation.first?.namespace == "team-a",
            "fresh admin context must seed v1/pods in team-a only, got \(store.recentResourceNavigation)"
        )

        // A refused switch must also restore the usable workspace, including resource data.
        await store.selectContext(blockedPlugin)
        precondition(store.errorMessage?.contains(pluginDenial) == true, "identify a blocked plugin on context switch")
        precondition(store.connectionState == .ready && store.selectedContext?.name == "admin")
        precondition(store.resources.contains(where: { $0.name == "web-0" }), "restore the previous context's pods")
        store.errorMessage = nil

        // Attempting to switch from connected admin to broken-ref must keep admin connected!
        await store.selectContext(brokenRef)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "admin", "failed context switch must preserve connected admin context")
        precondition(store.errorMessage != nil, "failed switch while connected must explain error")
        store.errorMessage = nil
        precondition(store.selectedResourceType?.gvr == "v1/pods", "failed switch to broken-ref must preserve admin selectedResourceType")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "failed switch to broken-ref must preserve admin Back/Forward state")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "admin",
            "failed switch to broken-ref must leave admin history untouched, got \(store.recentResourceNavigation)"
        )

        guard let podsType = store.discoveredResources.first(where: { $0.gvr == "v1/pods" }) else {
            fatalError("expected v1/pods")
        }
        await store.selectResourceType(podsType)
        await store.loadResources()
        guard let adminPod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected admin pod web-0")
        }
        store.selectedResources = [adminPod.id]
        await store.loadSelectedResourceSummary(for: adminPod.id)
        precondition(!store.isHydratingSelectedResource, "hydration loading must settle on success")
        precondition(store.selectedResourceHydrationDiagnostic == nil, "admin hydration must succeed")
        precondition(store.resource(for: adminPod.id)?.raw != nil, "admin pod must be hydrated")
        precondition(store.metricsDiagnostic?.category == .metricsUnavailable, "404 metrics must classify as .metricsUnavailable, got \(String(describing: store.metricsDiagnostic))")

        let adminEventsPoll = await store.loadEvents(for: adminPod)
        precondition(adminEventsPoll, "admin events should allow continued polling")
        precondition(store.eventsDiagnostic == nil && store.events.count == 1, "expected 1 event on admin")

        // evaluateAccess returns inline Result without triggering modal errorMessage.
        let accessResult = await store.evaluateAccess(verb: "update", type: deploymentsType, namespace: "team-a", name: "web", subresource: "")
        guard case let .success(review) = accessResult, !review.allowed else {
            fatalError("expected evaluateAccess update denial, got \(accessResult)")
        }
        precondition(store.errorMessage == nil, "evaluateAccess must not raise modal errorMessage")

        // Previous logs missing -> offers current-logs recovery; current logs stream cleanly.
        await store.openLogs(for: adminPod, container: "web", previous: true, timestamps: true, follow: false)
        precondition(store.logDiagnostic?.canSwitchToCurrentLogs == true, "missing previous container must offer current-logs recovery")

        await store.openLogs(for: adminPod, container: "web", previous: false, timestamps: true, follow: false)
        for _ in 0..<40 where store.logLines.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(store.logDiagnostic == nil, "current logs should succeed without diagnostic")
        precondition(store.logLines.count == 2, "expected 2 streamed log lines, got \(store.logLines)")
        await store.closeLogs()
        precondition(store.activeLogStreamID == nil && !store.isLoadingLogs && store.logDiagnostic == nil, "closeLogs must cleanly reset log state")

        // Rollout history succeeds on admin and rollback checks read-only + `update` verb!
        await store.selectResourceType(deploymentsType)
        await store.loadResources()
        guard let adminDep = store.resources.first(where: { $0.name == "web" }) else {
            fatalError("expected admin deployment web")
        }
        await store.loadRolloutHistory(for: adminDep, type: deploymentsType)
        precondition(store.rolloutDiagnostic == nil, "admin rollout history must succeed")
        guard let history = store.rolloutHistory,
              history.revisions.count == 2,
              history.revisions.contains(where: \.active),
              let rev = history.revisions.first(where: { !$0.active && $0.rollbackEligible }) else {
            fatalError("expected 2 rollout revisions with an active revision and an inactive rollback-eligible candidate, got \(String(describing: store.rolloutHistory))")
        }
        precondition(store.isReadOnly, "expected Read-only Mode to still be active on admin before rollback & secondary CoreClient guard checks")
        let roRollback = await store.rollbackDeploymentRevision(rev, history: history)
        precondition(!roRollback && store.rolloutRollbackDiagnostic?.category == .readOnly, "read-only mode must block rollback")
        precondition(
            store.rolloutRollbackDiagnostic?.recoveryHint.contains("⌥⌘L") == true,
            "read-only rollback diagnostic recoveryHint must mention ⌥⌘L, got \(String(describing: store.rolloutRollbackDiagnostic?.recoveryHint))"
        )

        // 10. Secondary CoreClient automatically synchronizes explicit kubeconfig + selected context + disposable boundary + authoritative read_only guard!
        do {
            let secondary = CoreClient()
            defer { secondary.stop() }
            let nsEnvelope = try await secondary.request("namespace.list")
            let secondaryNamespaces = nsEnvelope.result?.arrayValue?.compactMap(\.stringValue) ?? []
            precondition(secondaryNamespaces.contains("team-a"), "secondary CoreClient must inherit explicit kubeconfig + admin context, got \(secondaryNamespaces)")

            try await assertReadOnlyBlocked(
                secondary,
                operation: "resource.delete",
                parameters: .object([
                    "gvr": .string("v1/pods"),
                    "namespace": .string("team-a"),
                    "name": .string("k9k-nonexistent-readonly-guard"),
                    "confirm": .bool(true),
                ])
            )
            try await assertReadOnlyBlocked(
                secondary,
                operation: "context.update",
                parameters: .object([
                    "name": .string("admin"),
                    "namespace": .string("team-a"),
                    "confirm": .bool(true),
                ])
            )
            try await assertReadOnlyBlocked(
                secondary,
                operation: "deployment.rollback",
                parameters: .object([
                    "namespace": .string("team-a"),
                    "name": .string("k9k-nonexistent-readonly-guard"),
                    "revision": .number(1),
                    "confirm": .bool(true),
                ])
            )
        }

        store.isReadOnly = false
        let deniedRollback = await store.rollbackDeploymentRevision(rev, history: history)
        precondition(!deniedRollback, "synthetic policy denies deployments update")
        precondition(store.rolloutRollbackDiagnostic?.category == .forbidden, "expected forbidden rollback diagnostic, got \(String(describing: store.rolloutRollbackDiagnostic))")
        precondition(store.rolloutRollbackDiagnostic?.accessCheckPrefill?.verb == "update", "rollback check must use update verb")

        // 10b. Dedicated per-context navigation history & kubeconfig switch isolation (U1).
        let navContextsPath = scratch.appendingPathComponent("nav-contexts.yaml")
        let navContextsYAML = """
        apiVersion: v1
        kind: Config
        current-context: ctx-a
        clusters:
          - name: local-fake
            cluster:
              server: \(serverURL)
              insecure-skip-tls-verify: true
        users:
          - name: admin-user
            user:
              token: admin-token
        contexts:
          - name: ctx-a
            context:
              cluster: local-fake
              user: admin-user
              namespace: team-a
          - name: ctx-b
            context:
              cluster: local-fake
              user: admin-user
              namespace: team-a
        """
        try navContextsYAML.write(to: navContextsPath, atomically: true, encoding: .utf8)

        // 1) Switching kubeconfig files resets prior navigation history cleanly with zero leakage.
        await store.reloadKubeconfig(path: navContextsPath.path)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "ctx-a", "nav-contexts.yaml must connect to ctx-a, got \(store.connectionState) / \(String(describing: store.selectedContext?.name))")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "ctx-a must seed v1/pods, got \(String(describing: store.selectedResourceType?.gvr))")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "ctx-a initial kubeconfig switch must disable Back and Forward")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "ctx-a" &&
                store.recentResourceNavigation.first?.resource == "pods",
            "kubeconfig switch must reset prior multi-persona history and seed ctx-a only, got \(store.recentResourceNavigation)"
        )
        guard let ctxA = store.contexts.first(where: { $0.name == "ctx-a" }),
              let ctxB = store.contexts.first(where: { $0.name == "ctx-b" }),
              let navPodsType = store.discoveredResources.first(where: { $0.gvr == "v1/pods" }),
              let navDeploymentsType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/deployments" }),
              let navReplicaSetsType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/replicasets" }),
              let navEventsType = store.discoveredResources.first(where: { $0.gvr == "v1/events" }) else {
            fatalError("expected ctx-a, ctx-b, pods, deployments, replicasets, and events in nav-contexts.yaml")
        }

        // 2) Exact U1 Pod -> Pod context switch: ctx-a (Pod) -> ctx-b (fresh) seeds entry 0 cleanly.
        await store.selectContext(ctxB)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "ctx-b", "expected active ctx-b")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "fresh ctx-b must land on v1/pods, got \(String(describing: store.selectedResourceType?.gvr))")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "fresh ctx-b must start with Back and Forward disabled")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "ctx-b" &&
                store.recentResourceNavigation.first?.resource == "pods",
            "fresh ctx-b must seed entry 0 even when switching Pod -> Pod, got \(store.recentResourceNavigation)"
        )

        await store.selectResourceType(navDeploymentsType)
        await store.loadResources()
        precondition(store.canNavigateBack && !store.canNavigateForward, "Pod -> Deployment in ctx-b must enable Back")
        await store.navigateBack()
        precondition(store.selectedResourceType?.gvr == "v1/pods", "navigateBack in ctx-b must return to v1/pods")
        precondition(!store.canNavigateBack && store.canNavigateForward, "navigateBack in ctx-b must enable Forward")
        await store.navigateForward()
        precondition(store.selectedResourceType?.gvr == "apps/v1/deployments", "navigateForward in ctx-b must return to apps/v1/deployments")
        precondition(store.canNavigateBack && !store.canNavigateForward, "navigateForward in ctx-b must restore Back-only state")

        // 3) Isolated per-context stacks & revisit cursor preservation.
        await store.selectContext(ctxA)
        precondition(store.selectedContext?.name == "ctx-a", "expected revisit to ctx-a")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "revisiting ctx-a must restore its last cursor (v1/pods)")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "ctx-a must still have only entry 0")

        await store.selectResourceType(navDeploymentsType)
        await store.loadResources()
        await store.selectResourceType(navReplicaSetsType)
        await store.loadResources()
        await store.navigateBack()
        precondition(store.selectedResourceType?.gvr == "apps/v1/deployments", "ctx-a Back from ReplicaSet must land on Deployment")
        precondition(store.canNavigateBack && store.canNavigateForward, "ctx-a at Deployment must have both Back (Pod) and Forward (ReplicaSet)")

        await store.selectContext(ctxB)
        precondition(store.selectedContext?.name == "ctx-b", "expected revisit to ctx-b")
        precondition(store.selectedResourceType?.gvr == "apps/v1/deployments", "revisiting ctx-b must restore Deployment")
        precondition(store.canNavigateBack && !store.canNavigateForward, "revisiting ctx-b must preserve Back=true, Forward=false")

        await store.selectResourceType(navEventsType)
        await store.loadResources()
        precondition(store.selectedResourceType?.gvr == "v1/events" && store.canNavigateBack && !store.canNavigateForward, "ctx-b Deployment -> Event must append to ctx-b only")

        await store.selectContext(ctxA)
        precondition(store.selectedContext?.name == "ctx-a", "expected return to ctx-a")
        precondition(store.selectedResourceType?.gvr == "apps/v1/deployments", "returning to ctx-a must still restore Deployment")
        precondition(store.canNavigateBack && store.canNavigateForward, "returning to ctx-a must preserve both Back (Pod) and Forward (ReplicaSet)")
        precondition(store.recentResourceNavigation.allSatisfy { $0.contextName == "ctx-a" }, "ctx-a recentResourceNavigation must have zero ctx-b leakage")
        precondition(!store.recentResourceNavigation.contains(where: { $0.resource == "events" }), "ctx-b Event visit must never leak into ctx-a")
        let ctxARecentKeys = store.recentResourceNavigation.map { "\($0.resourceTypeID)\u{0}\($0.namespace)\u{0}\($0.labelSelector)\u{0}\($0.fieldSelector)" }
        precondition(store.recentResourceNavigation.count == 3 && Set(ctxARecentKeys).count == ctxARecentKeys.count, "ctx-a recentResourceNavigation must have 3 unique rows without duplicates")

        await store.navigateBack()
        precondition(store.selectedResourceType?.gvr == "v1/pods", "ctx-a Back must reach Pod")
        await store.navigateForward()
        precondition(store.selectedResourceType?.gvr == "apps/v1/deployments", "ctx-a Forward must reach Deployment")
        await store.navigateForward()
        precondition(store.selectedResourceType?.gvr == "apps/v1/replicasets", "ctx-a second Forward must reach ReplicaSet")

        guard let podRecentEntry = store.recentResourceNavigation.first(where: { $0.resource == "pods" }) else {
            fatalError("expected Pod entry in ctx-a recentResourceNavigation")
        }
        await store.openRecentNavigation(podRecentEntry)
        precondition(store.selectedResourceType?.gvr == "v1/pods", "openRecentNavigation must jump directly to Pod")
        precondition(!store.canNavigateBack && store.canNavigateForward, "jumping to entry 0 via openRecentNavigation must update cursor cleanly")

        // Re-visiting Pod at the head of the stack keeps the linear Back stack intact while deduplicating recent rows.
        await store.navigateForward()
        await store.navigateForward()
        await store.selectResourceType(navPodsType)
        await store.loadResources()
        let dedupedKeys = store.recentResourceNavigation.map { "\($0.resourceTypeID)\u{0}\($0.namespace)\u{0}\($0.labelSelector)\u{0}\($0.fieldSelector)" }
        precondition(store.recentResourceNavigation.count == 3 && Set(dedupedKeys).count == dedupedKeys.count, "recentResourceNavigation must deduplicate repeated visits while preserving Back stack")
        precondition(store.recentResourceNavigation.first?.resource == "pods", "most recent Pod visit must appear first in recentResourceNavigation")
        await store.navigateBack()
        precondition(store.selectedResourceType?.gvr == "apps/v1/replicasets", "linear Back stack must still return to ReplicaSet before the repeated Pod visit")

        // 4) Same-file reloadKubeconfig() after rewriting nav-contexts.yaml on disk (removing ctx-a so current-context ctx-b takes over) clears prior transient state & seeds fresh Entry 0.
        await store.reloadKubeconfig(path: navContextsPath.path)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "ctx-a", "resetting to nav-contexts.yaml must land on ctx-a")
        store.searchText = "web"
        store.labelSelector = "app=web"
        store.fieldSelector = "status.phase=Running"
        _ = store.addCustomNamespace("stale-ns")
        precondition(store.selectedNamespace == "stale-ns" && store.customNamespaces.contains("stale-ns"), "expected planted custom namespace on ctx-a")

        let rewrittenToCtxBOnly = """
        apiVersion: v1
        kind: Config
        current-context: ctx-b
        clusters:
          - name: local-fake
            cluster:
              server: \(serverURL)
              insecure-skip-tls-verify: true
        users:
          - name: admin-user
            user:
              token: admin-token
        contexts:
          - name: ctx-b
            context:
              cluster: local-fake
              user: admin-user
              namespace: team-a
        """
        try rewrittenToCtxBOnly.write(to: navContextsPath, atomically: true, encoding: .utf8)
        await store.reloadKubeconfig()
        precondition(store.connectionState == .ready && store.selectedContext?.name == "ctx-b", "same-file reloadKubeconfig must follow rewritten current-context ctx-b, got \(store.connectionState) / \(String(describing: store.selectedContext?.name))")
        precondition(store.searchText.isEmpty && store.labelSelector.isEmpty && store.fieldSelector.isEmpty, "implicit context switch on reloadKubeconfig must clear stale searchText and selectors")
        precondition(store.customNamespaces.isEmpty, "implicit context switch on reloadKubeconfig must clear stale customNamespaces")
        precondition(store.selectedNamespace == "team-a", "implicit context switch to ctx-b must settle ctx-b default namespace team-a, got \(store.selectedNamespace)")
        precondition(store.selectedResourceType?.gvr == "v1/pods", "fresh ctx-b after implicit reload switch must land on v1/pods")
        precondition(!store.canNavigateBack && !store.canNavigateForward, "fresh ctx-b after implicit reload switch must start at Entry 0")
        precondition(
            store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "ctx-b" &&
                store.recentResourceNavigation.first?.resource == "pods" &&
                store.recentResourceNavigation.first?.labelSelector.isEmpty == true &&
                store.recentResourceNavigation.first?.fieldSelector.isEmpty == true,
            "fresh ctx-b Entry 0 must have empty selectors and zero leakage from ctx-a, got \(store.recentResourceNavigation)"
        )
        try navContextsYAML.write(to: navContextsPath, atomically: true, encoding: .utf8)

        // 5) Navigation history persistence round-trip drops legacy nil-context entries, starts cold launch on default v1/pods, and keeps contexts isolated.
        do {
            let roundTripConfig = AppRuntimeConfiguration(
                isDisposableOnly: true,
                initialKubeconfigPath: navContextsPath.path,
                initialReadOnlyOverride: false
            )
            let roundTripDefaults = roundTripConfig.makeUserDefaults()
            let seededHistory: [ResourceNavigationEntry] = [
                ResourceNavigationEntry(
                    resourceTypeID: "/v1/events",
                    kind: "Event",
                    resource: "events",
                    namespace: "team-a",
                    labelSelector: "",
                    fieldSelector: "",
                    contextName: nil,
                    visitedAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                ResourceNavigationEntry(
                    resourceTypeID: "apps/v1/deployments",
                    kind: "Deployment",
                    resource: "deployments",
                    namespace: "team-a",
                    labelSelector: "",
                    fieldSelector: "",
                    contextName: "ctx-a",
                    visitedAt: Date(timeIntervalSince1970: 1_700_000_100)
                ),
                ResourceNavigationEntry(
                    resourceTypeID: "apps/v1/replicasets",
                    kind: "ReplicaSet",
                    resource: "replicasets",
                    namespace: "team-a",
                    labelSelector: "",
                    fieldSelector: "",
                    contextName: "ctx-b",
                    visitedAt: Date(timeIntervalSince1970: 1_700_000_200)
                ),
            ]
            let encodedHistory = try JSONEncoder().encode(seededHistory)
            roundTripDefaults.set(encodedHistory, forKey: "k9k.resourceNavigationHistory.v1")

            let roundTripStore = ClusterStore(configuration: roundTripConfig)
            defer {
                roundTripStore.shutdown()
                AppRuntimeConfiguration.setActivePreferences(store.preferencesStore)
                CoreClient.setApplicationSelectedContext(store.selectedContext?.name)
            }
            await roundTripStore.connect()
            precondition(roundTripStore.connectionState == .ready && roundTripStore.selectedContext?.name == "ctx-a", "round-trip store must connect to ctx-a, got \(roundTripStore.connectionState) / \(String(describing: roundTripStore.selectedContext?.name))")
            precondition(roundTripStore.selectedResourceType?.gvr == "v1/pods", "cold launch on ctx-a must land on default v1/pods even with persisted Deployment history, got \(String(describing: roundTripStore.selectedResourceType?.gvr))")
            precondition(roundTripStore.canNavigateBack && !roundTripStore.canNavigateForward, "persisted ctx-a history must survive cold launch so Back returns to persisted Deployment")
            precondition(
                roundTripStore.recentResourceNavigation.count == 2 &&
                    roundTripStore.recentResourceNavigation.allSatisfy { $0.contextName == "ctx-a" } &&
                    !roundTripStore.recentResourceNavigation.contains(where: { $0.resource == "events" || $0.resource == "replicasets" }),
                "cold launch ctx-a recentResourceNavigation must drop legacy nil-context entries and never leak ctx-b, got \(roundTripStore.recentResourceNavigation)"
            )
            guard let persistedData = roundTripDefaults.data(forKey: "k9k.resourceNavigationHistory.v1"),
                  let persistedEntries = try? JSONDecoder().decode([ResourceNavigationEntry].self, from: persistedData) else {
                fatalError("expected persisted navigation history in ephemeral defaults suite")
            }
            precondition(!persistedEntries.contains(where: { $0.contextName == nil || $0.resource == "events" }), "re-persisted history must drop legacy nil-context entries, got \(persistedEntries)")
            precondition(persistedEntries.contains(where: { $0.contextName == "ctx-b" && $0.resource == "replicasets" }), "persisting ctx-a must preserve ctx-b history in storage, got \(persistedEntries)")

            await roundTripStore.navigateBack()
            precondition(roundTripStore.selectedResourceType?.gvr == "apps/v1/deployments" && roundTripStore.selectedNamespace == "team-a", "navigateBack on round-trip store must restore persisted ctx-a Deployment in team-a")
        }

        // 10c. Watch reconnect cap: the fake server ends every watch for this
        // persona as soon as it starts. K9k must relist at most 3 times, then
        // stop with an inline watch_closed diagnostic, and a manual Retry must
        // reset the attempt counter. Pod web-0's resourceVersion is the
        // server-side count of pod lists for this persona.
        let watchClosingPath = scratch.appendingPathComponent("watch-closing.yaml")
        let watchClosingYAML = """
        apiVersion: v1
        kind: Config
        current-context: watch-closing
        clusters:
          - name: local-fake
            cluster:
              server: \(serverURL)
              insecure-skip-tls-verify: true
        users:
          - name: watch-closing-user
            user:
              token: watch-closing-token
        contexts:
          - name: watch-closing
            context:
              cluster: local-fake
              user: watch-closing-user
              namespace: team-a
        """
        try watchClosingYAML.write(to: watchClosingPath, atomically: true, encoding: .utf8)

        func watchClosingListCount() -> Int? {
            store.resources.first(where: { $0.name == "web-0" })?.resourceVersion.flatMap { Int($0) }
        }
        func isWatchClosedDiagnostic(_ diagnostic: OperationalDiagnostic?) -> Bool {
            diagnostic?.rawDetail.contains("stopped reconnecting the resource watch") == true
        }
        // Backoff is 0.5s + 2s + 4.5s before the cap; allow generous slack.
        func waitForWatchClosedDiagnostic(_ message: String) async throws {
            for _ in 0..<400 where !isWatchClosedDiagnostic(store.watchDiagnostic) {
                try await Task.sleep(for: .milliseconds(50))
            }
            precondition(
                isWatchClosedDiagnostic(store.watchDiagnostic),
                "\(message), got watchDiagnostic=\(String(describing: store.watchDiagnostic)), lists=\(String(describing: watchClosingListCount()))"
            )
        }

        await store.reloadKubeconfig(path: watchClosingPath.path)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "watch-closing", "watch-closing.yaml must connect, got \(store.connectionState) / \(String(describing: store.selectedContext?.name))")
        precondition(store.selectedResourceType?.gvr == "v1/pods" && store.selectedNamespace == "team-a", "watch-closing must land on v1/pods in team-a, got \(String(describing: store.selectedResourceType?.gvr)) / \(store.selectedNamespace)")

        // The automatic load's reconnect chain must end at the cap instead of relisting forever.
        try await waitForWatchClosedDiagnostic("repeated watch closes must stop reconnecting with a watch_closed diagnostic")
        precondition(store.watchDiagnostic?.canRetry == true, "watch_closed diagnostic must offer Retry")
        precondition(store.resourceListDiagnostic == nil && store.errorMessage == nil, "watch_closed must stay inline without list or modal errors")

        // Manual Retry (the banner calls loadResources()) resets the counter: exactly 3 more relists, then the cap again.
        await store.loadResources()
        guard let retryList = watchClosingListCount() else {
            fatalError("expected web-0 with a numeric list count after Retry, got \(store.resources)")
        }
        precondition(store.watchDiagnostic == nil, "manual Retry must clear the watch_closed diagnostic")
        try await waitForWatchClosedDiagnostic("watch reconnects after manual Retry must stop at the cap again")
        precondition(
            watchClosingListCount() == retryList + 3,
            "expected exactly 3 relists after manual Retry (counter reset, then capped), got \(String(describing: watchClosingListCount())) from \(retryList)"
        )
        try await Task.sleep(for: .seconds(1))
        precondition(watchClosingListCount() == retryList + 3, "no relist may follow the cap, got \(String(describing: watchClosingListCount())) from \(retryList)")
        precondition(isWatchClosedDiagnostic(store.watchDiagnostic), "watch_closed diagnostic must persist after the cap")
        precondition(store.resources.contains(where: { $0.name == "web-0" }), "capped watch must keep the last listed resources visible")

        // 10d. Log streams superseded, closed or abandoned while logs.open is
        // still pending must not stay open in the helper. The fake server
        // delays follow=true log headers by 1s, holds the body until the
        // client disconnects, and stamps the number it is holding into web-0's
        // resourceVersion.
        let logFollowPath = scratch.appendingPathComponent("log-follow.yaml")
        let logFollowYAML = """
        apiVersion: v1
        kind: Config
        current-context: log-follow
        clusters:
          - name: local-fake
            cluster:
              server: \(serverURL)
              insecure-skip-tls-verify: true
        users:
          - name: log-follow-user
            user:
              token: log-follow-token
        contexts:
          - name: log-follow
            context:
              cluster: local-fake
              user: log-follow-user
              namespace: team-a
        """
        try logFollowYAML.write(to: logFollowPath, atomically: true, encoding: .utf8)

        await store.reloadKubeconfig(path: logFollowPath.path)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "log-follow", "log-follow.yaml must connect, got \(store.connectionState) / \(String(describing: store.selectedContext?.name))")
        store.selectedNamespace = "team-a"
        await store.loadResources()
        guard let logFollowPod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected pod web-0 on log-follow persona, got \(store.resources)")
        }

        func heldLogFollowStreams() async -> Int? {
            await store.loadResources()
            return store.resources.first(where: { $0.name == "web-0" })?.resourceVersion.flatMap { Int($0) }
        }
        func waitForHeldLogFollowStreams(_ expected: Int, _ message: String) async throws {
            var held = await heldLogFollowStreams()
            for _ in 0..<60 where held != expected {
                try await Task.sleep(for: .milliseconds(50))
                held = await heldLogFollowStreams()
            }
            precondition(held == expected, "\(message), got \(String(describing: held)) held follow log streams")
        }
        // Starts a follow open and returns once its logs.open is pending in the helper.
        func startPendingFollowOpen() async throws -> (task: Task<Void, Never>, streamID: String) {
            let earlierStreamID = store.activeLogStreamID
            let task = Task { @MainActor in
                await store.openLogs(for: logFollowPod, container: "web", follow: true)
            }
            for _ in 0..<200 where store.activeLogStreamID == nil || store.activeLogStreamID == earlierStreamID {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let streamID = store.activeLogStreamID, streamID != earlierStreamID else {
                fatalError("follow openLogs never recorded a pending stream ID")
            }
            // Well inside the fake server's 1s header delay.
            try await Task.sleep(for: .milliseconds(100))
            precondition(store.isLoadingLogs && store.activeLogStreamID == streamID, "follow logs.open must still be pending")
            return (task, streamID)
        }
        try await waitForHeldLogFollowStreams(0, "log-follow persona must start with no held log streams")

        // Caller cancellation drops CoreClient's continuation, but the helper
        // still opens the stream; K9k must cancel it once the open settles.
        let abandoned = try await startPendingFollowOpen()
        abandoned.task.cancel()
        await abandoned.task.value
        precondition(store.activeLogStreamID == nil && !store.isLoadingLogs && store.logDiagnostic == nil, "a cancelled openLogs must leave no active log state or diagnostic")
        try await waitForHeldLogFollowStreams(0, "a cancelled pending log open must not leave a helper stream following the pod")

        // Superseding a pending open (container/option switch) keeps only the newest stream.
        let superseded = try await startPendingFollowOpen()
        await store.openLogs(for: logFollowPod, container: "web", follow: true)
        await superseded.task.value
        let currentLogStreamID = store.activeLogStreamID
        precondition(currentLogStreamID != nil && currentLogStreamID != superseded.streamID && !store.isLoadingLogs && store.logDiagnostic == nil, "the newer follow open must own the log view")
        try await waitForHeldLogFollowStreams(1, "a superseded pending log open must leave only the current helper stream")
        precondition(store.activeLogStreamID == currentLogStreamID, "settling the superseded open must not disturb the current stream")

        // Closing the view while a newer open is pending releases everything.
        let closedWhilePending = try await startPendingFollowOpen()
        await store.closeLogs()
        await closedWhilePending.task.value
        precondition(store.activeLogStreamID == nil && !store.isLoadingLogs, "closeLogs during a pending open must leave no active log stream")
        try await waitForHeldLogFollowStreams(0, "closeLogs during a pending open must not leave helper log streams open")

        // 11. Verify disposable-only mode never mutated personal UserDefaults.standard (including ImageScanPreferences)!
        ImageScanPreferences.save(ImageScanConfiguration(executablePath: "/usr/bin/true", argumentTemplate: "{{image}}", reportFormat: .raw))
        precondition(ImageScanPreferences.load().executablePath == "/usr/bin/true", "disposable ImageScanPreferences must round-trip in ephemeral suite")
        let standardAfter = UserDefaults.standard.object(forKey: sentinelKey) as? String
        let standardScanAfter = UserDefaults.standard.data(forKey: scanPrefKey)
        precondition(standardBefore == standardAfter, "disposable-only session mutated UserDefaults.standard!")
        precondition(standardScanBefore == standardScanAfter, "disposable-only ImageScanPreferences mutated UserDefaults.standard!")
    }
}
