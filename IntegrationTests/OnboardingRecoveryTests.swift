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
        try await runAll(serverURL: serverURL, scratch: scratch)
        print("OnboardingRecoveryTests passed")
    }

    @MainActor
    private static func runAll(serverURL: String, scratch: URL) async throws {
        // Pure model unit assertions first.
        precondition(NamespaceValidator.isValidDNS1123Label("team-a"), "valid DNS-1123 label rejected")
        precondition(NamespaceValidator.isValidDNS1123Label("k9k-fixtures"), "valid DNS-1123 label rejected")
        precondition(!NamespaceValidator.isValidDNS1123Label("Team_A"), "uppercase/underscore namespace accepted")
        precondition(!NamespaceValidator.isValidDNS1123Label("-bad"), "leading hyphen namespace accepted")
        precondition(!NamespaceValidator.isValidDNS1123Label(""), "empty namespace accepted")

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
        users:
          - name: restricted-user
            user:
              token: restricted-token
          - name: admin-user
            user:
              token: admin-token
          - name: expired-user
            user:
              token: expired-token
        contexts:
          - name: restricted
            context:
              cluster: local-fake
              user: restricted-user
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

        // 1. First-run missing kubeconfig (even though isolated HOME/.kube/config has a decoy!)
        await store.connect()
        precondition(store.isDisposableOnly, "store must report disposable-only session")
        precondition(store.connectionState == .needsKubeconfig, "expected .needsKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "missing", "expected missing kubeconfig status, got \(String(describing: store.kubeconfigStatus))")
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
            await store.selectContext(prodExternal)
            precondition(store.connectionState != .ready && store.selectedContext == nil, "explicitly selecting external context must stay disconnected")
            precondition(store.contextSelectionError != nil, "selecting external context must surface inline error")
        } else {
            fatalError("expected prod-external context entry in parsed kubeconfig")
        }

        // 3. Unset current-context with selectable contexts
        await store.reloadKubeconfig(path: multiPersonaPath.path)
        precondition(store.connectionState == .needsContextSelection, "expected .needsContextSelection, got \(store.connectionState)")
        precondition(store.contexts.count == 4, "expected 4 synthetic contexts, got \(store.contexts.count)")
        precondition(store.selectedContext == nil, "unset current-context must not falsely select contexts.first")

        // Attempting to connect to broken-ref from onboarding surfaces inline contextSelectionError (no modal alert!).
        guard let brokenRef = store.contexts.first(where: { $0.name == "broken-ref" }),
              let restricted = store.contexts.first(where: { $0.name == "restricted" }),
              let expired = store.contexts.first(where: { $0.name == "expired" }),
              let admin = store.contexts.first(where: { $0.name == "admin" }) else {
            fatalError("expected broken-ref, restricted, expired, and admin contexts")
        }
        await store.selectContext(brokenRef)
        precondition(store.connectionState == .needsContextSelection, "broken-ref selection from onboarding must stay on onboarding, got \(store.connectionState)")
        precondition(store.contextSelectionError != nil, "broken-ref failure must populate inline contextSelectionError")
        precondition(store.errorMessage == nil, "broken-ref failure on onboarding must not raise modal errorMessage")

        // 4. Enable Read-Only mode BEFORE selecting restricted context (must remain allowed!)
        store.isReadOnly = true
        await store.selectContext(restricted)
        precondition(store.connectionState == .ready, "restricted context should connect in read-only mode, got \(store.connectionState)")
        precondition(store.contextSelectionError == nil, "successful context selection must clear contextSelectionError")
        precondition(store.selectedContext?.name == "restricted", "active context mismatch")
        precondition(store.namespaceDiagnostic?.category == .forbidden, "expected forbidden namespaceDiagnostic")
        precondition(store.errorMessage == nil, "namespace list 403 must be inline, not modal: \(String(describing: store.errorMessage))")
        precondition(store.selectedNamespace == "team-a", "must auto-select context default namespace team-a, got \(store.selectedNamespace)")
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

        // 9. Switch to admin persona while still in Read-Only mode -> full recovery!
        await store.selectContext(admin)
        precondition(store.connectionState == .ready, "admin context should connect")
        precondition(store.namespaceDiagnostic == nil, "admin should list namespaces cleanly")
        precondition(store.namespaces.contains("team-a") && store.namespaces.contains("default"), "expected admin namespaces")

        // Attempting to switch from connected admin to broken-ref must keep admin connected!
        await store.selectContext(brokenRef)
        precondition(store.connectionState == .ready && store.selectedContext?.name == "admin", "failed context switch must preserve connected admin context")
        precondition(store.errorMessage != nil, "failed switch while connected must explain error")
        store.errorMessage = nil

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
        guard let history = store.rolloutHistory, let rev = history.revisions.first else {
            fatalError("expected rollout revision")
        }
        let roRollback = await store.rollbackDeploymentRevision(rev, history: history)
        precondition(!roRollback && store.rolloutRollbackDiagnostic?.category == .readOnly, "read-only mode must block rollback")

        store.isReadOnly = false
        let deniedRollback = await store.rollbackDeploymentRevision(rev, history: history)
        precondition(!deniedRollback, "synthetic policy denies deployments update")
        precondition(store.rolloutRollbackDiagnostic?.category == .forbidden, "expected forbidden rollback diagnostic, got \(String(describing: store.rolloutRollbackDiagnostic))")
        precondition(store.rolloutRollbackDiagnostic?.accessCheckPrefill?.verb == "update", "rollback check must use update verb")

        // 10. Secondary CoreClient automatically synchronizes explicit kubeconfig + selected context + disposable boundary!
        let secondary = CoreClient()
        defer { secondary.stop() }
        let nsEnvelope = try await secondary.request("namespace.list")
        let secondaryNamespaces = nsEnvelope.result?.arrayValue?.compactMap(\.stringValue) ?? []
        precondition(secondaryNamespaces.contains("team-a"), "secondary CoreClient must inherit explicit kubeconfig + admin context, got \(secondaryNamespaces)")

        // 11. Verify disposable-only mode never mutated personal UserDefaults.standard (including ImageScanPreferences)!
        ImageScanPreferences.save(ImageScanConfiguration(executablePath: "/usr/bin/true", argumentTemplate: "{{image}}", reportFormat: .raw))
        precondition(ImageScanPreferences.load().executablePath == "/usr/bin/true", "disposable ImageScanPreferences must round-trip in ephemeral suite")
        let standardAfter = UserDefaults.standard.object(forKey: sentinelKey) as? String
        let standardScanAfter = UserDefaults.standard.data(forKey: scanPrefKey)
        precondition(standardBefore == standardAfter, "disposable-only session mutated UserDefaults.standard!")
        precondition(standardScanBefore == standardScanAfter, "disposable-only ImageScanPreferences mutated UserDefaults.standard!")
    }
}
