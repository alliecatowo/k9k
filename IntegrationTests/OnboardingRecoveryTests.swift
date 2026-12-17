import Foundation

/// End-to-end Swift behavioral suite exercising real `ClusterStore` +
/// `CoreClient` + real `k9k-core` against synthetic kubeconfigs and a local
/// loopback TLS fake Kubernetes API server inside an isolated HOME.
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
        """
        try multiPersonaYAML.write(to: multiPersonaPath, atomically: true, encoding: .utf8)

        let store = ClusterStore()
        defer { store.shutdown() }

        // 1. First-run missing kubeconfig (even though isolated HOME/.kube/config has a decoy!)
        await store.connect()
        precondition(store.connectionState == .needsKubeconfig, "expected .needsKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "missing", "expected missing kubeconfig status, got \(String(describing: store.kubeconfigStatus))")
        precondition(store.selectedContext == nil, "missing kubeconfig must not set selectedContext")
        precondition(store.contexts.isEmpty, "missing explicit KUBECONFIG must never fall back to HOME/.kube/config")
        precondition(store.errorMessage == nil, "first-run missing kubeconfig must render inline, not modal alert: \(String(describing: store.errorMessage))")

        // 2. Malformed YAML kubeconfig
        await store.reloadKubeconfig(path: invalidPath.path)
        precondition(store.connectionState == .invalidKubeconfig, "expected .invalidKubeconfig, got \(store.connectionState)")
        precondition(store.kubeconfigStatus?.state == "invalid", "expected invalid status")
        precondition(store.kubeconfigStatus?.diagnostics.isEmpty == false, "invalid kubeconfig must carry diagnostics")
        precondition(store.selectedContext == nil, "invalid kubeconfig must keep selectedContext nil")

        // 3. Unset current-context with selectable contexts
        await store.reloadKubeconfig(path: multiPersonaPath.path)
        precondition(store.connectionState == .needsContextSelection, "expected .needsContextSelection, got \(store.connectionState)")
        precondition(store.contexts.count == 3, "expected 3 synthetic contexts, got \(store.contexts.count)")
        precondition(store.selectedContext == nil, "unset current-context must not falsely select contexts.first")

        // 4. Enable Read-Only mode BEFORE selecting restricted context (must remain allowed!)
        store.isReadOnly = true
        guard let restricted = store.contexts.first(where: { $0.name == "restricted" }),
              let expired = store.contexts.first(where: { $0.name == "expired" }),
              let admin = store.contexts.first(where: { $0.name == "admin" }) else {
            fatalError("expected restricted, expired, and admin contexts")
        }

        await store.selectContext(restricted)
        precondition(store.connectionState == .ready, "restricted context should connect in read-only mode, got \(store.connectionState)")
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

        // 5. Inspector permission recovery (get, events, metrics)
        store.selectedResources = [pod.id]
        await store.loadSelectedResourceSummary(for: pod.id)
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

        // 9. Switch to admin persona while still in Read-Only mode -> full recovery!
        await store.selectContext(admin)
        precondition(store.connectionState == .ready, "admin context should connect")
        precondition(store.namespaceDiagnostic == nil, "admin should list namespaces cleanly")
        precondition(store.namespaces.contains("team-a") && store.namespaces.contains("default"), "expected admin namespaces")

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
        precondition(store.selectedResourceHydrationDiagnostic == nil, "admin hydration must succeed")
        precondition(store.resource(for: adminPod.id)?.raw != nil, "admin pod must be hydrated")
        precondition(store.metricsDiagnostic?.category == .metricsUnavailable, "404 metrics must classify as .metricsUnavailable, got \(String(describing: store.metricsDiagnostic))")

        let adminEventsPoll = await store.loadEvents(for: adminPod)
        precondition(adminEventsPoll, "admin events should allow continued polling")
        precondition(store.eventsDiagnostic == nil && store.events.count == 1, "expected 1 event on admin")

        // Previous logs missing -> offers current-logs recovery; current logs stream cleanly.
        await store.openLogs(for: adminPod, container: "web", previous: true, timestamps: true, follow: false)
        precondition(store.logDiagnostic?.canSwitchToCurrentLogs == true, "missing previous container must offer current-logs recovery")

        await store.openLogs(for: adminPod, container: "web", previous: false, timestamps: true, follow: false)
        // Wait briefly for the 2 streamed log lines from the local loopback server.
        for _ in 0..<40 where store.logLines.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(store.logDiagnostic == nil, "current logs should succeed without diagnostic")
        precondition(store.logLines.count == 2, "expected 2 streamed log lines, got \(store.logLines)")
        await store.closeLogs()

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

        // 10. Secondary CoreClient automatically synchronizes explicit kubeconfig + selected context!
        let secondary = CoreClient()
        defer { secondary.stop() }
        let nsEnvelope = try await secondary.request("namespace.list")
        let secondaryNamespaces = nsEnvelope.result?.arrayValue?.compactMap(\.stringValue) ?? []
        precondition(secondaryNamespaces.contains("team-a"), "secondary CoreClient must inherit explicit kubeconfig + admin context, got \(secondaryNamespaces)")
    }
}
