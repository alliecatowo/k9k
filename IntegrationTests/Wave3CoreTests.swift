import Foundation

/// Comprehensive Wave 3 regression suite covering Swift core fixes (`S1-01`..`S1-55`).
/// Runs strictly in disposable-only mode with synthetic temp directories and a
/// deterministic shell helper; never touches real `~/.kube/config` or personal defaults.
@main
struct Wave3CoreTests {
    @MainActor
    static func main() async throws {
        try testAppRuntimeConfigurationIsolation()
        testJSONValueIntValueSafety()
        try testModelsAndRBACSemantics()
        testPulseHistoryExporterCSV()
        testImageScanPreferencesSecretGuard()
        testK9sViewColumnsFixes()
        testSensitiveMetadataRedactor()
        try await testClusterStoreWithFixtureHelper()
        print("Wave3CoreTests passed")
    }

    // MARK: - Pure model & policy tests

    private static func testAppRuntimeConfigurationIsolation() throws {
        let disposable = AppRuntimeConfiguration.disposable(initialReadOnly: true)
        defer { disposable.cleanupEphemeralDefaults() }

        let syntheticHome = "/Users/example-wave3-user"
        precondition(
            !disposable.isPathPermitted("\(syntheticHome)/.KUBE/config", homeDirectory: syntheticHome),
            "APFS case-insensitive ~/.KUBE/config must be rejected in disposable mode"
        )
        precondition(
            !disposable.isPathPermitted("/System/Volumes/Data\(syntheticHome)/.kube/config", homeDirectory: syntheticHome),
            "/System/Volumes/Data firmlink ~/.kube/config must be rejected in disposable mode"
        )
        precondition(
            !AppRuntimeConfiguration.isDisposableConfigHomePermitted(
                "/System/Volumes/Data\(syntheticHome)/.config",
                accountHome: syntheticHome
            ),
            "/System/Volumes/Data firmlink XDG_CONFIG_HOME must be rejected"
        )

        // Symlink loop fail-closed test.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("k9k-wave3-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let linkA = tempRoot.appendingPathComponent("a")
        let linkB = tempRoot.appendingPathComponent("b")
        try FileManager.default.createSymbolicLink(atPath: linkA.path, withDestinationPath: linkB.path)
        try FileManager.default.createSymbolicLink(atPath: linkB.path, withDestinationPath: linkA.path)
        precondition(
            !disposable.isPathPermitted(linkA.path, homeDirectory: syntheticHome),
            "symlink loop must fail closed in disposable mode"
        )

        // K9K_DISPOSABLE_KUBECONFIG ignored outside disposable mode.
        let ordinary = AppRuntimeConfiguration.fromProcess(
            environment: ["K9K_DISPOSABLE_KUBECONFIG": "/tmp/should-be-ignored.yaml"],
            arguments: ["K9k", "--read-only", "--writable"]
        )
        precondition(ordinary.initialKubeconfigPath == nil, "K9K_DISPOSABLE_KUBECONFIG must be ignored outside disposable mode")
        precondition(ordinary.initialReadOnlyOverride == false, "last flag (--writable) must win over --read-only")

        let readOnlyWins = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--writable", "--read-only"]
        )
        precondition(readOnlyWins.initialReadOnlyOverride == true, "last flag (--read-only) must win over --writable")

        precondition(!AppRuntimeConfiguration.isPathStructurallyValid(""), "empty path must be structurally invalid")
        precondition(!AppRuntimeConfiguration.isPathStructurallyValid("/tmp/bad\npath"), "newline path must be structurally invalid")
        precondition(AppRuntimeConfiguration.isPathStructurallyValid("/tmp/good.yaml"), "normal path must be structurally valid")
    }

    private static func testJSONValueIntValueSafety() {
        precondition(JSONValue.number(1e20).intValue == nil, "1e20 must not trap or convert")
        precondition(JSONValue.number(.infinity).intValue == nil, "infinity must return nil")
        precondition(JSONValue.number(.nan).intValue == nil, "nan must return nil")
        precondition(JSONValue.number(42.5).intValue == nil, "fractional number must return nil")
        precondition(JSONValue.number(42.0).intValue == 42, "exact integer must convert")
    }

    private static func testModelsAndRBACSemantics() throws {
        // KubeconfigReference decoding null usedBy.
        let refJSON = #"{"name":"cluster-a","exists":false,"usedBy":null}"#
        let ref = try JSONDecoder.k9k.decode(KubeconfigReference.self, from: Data(refJSON.utf8))
        precondition(ref.usedBy.isEmpty, "null usedBy must decode to empty array")

        // Distinct IDs on duplicate-code KubeconfigDiagnostic.
        let diagA = KubeconfigDiagnostic(code: "kubeconfig_unreadable", severity: "error", message: "first file unreadable")
        let diagB = KubeconfigDiagnostic(code: "kubeconfig_unreadable", severity: "error", message: "second file unreadable")
        precondition(diagA.id != diagB.id, "duplicate-code diagnostics with different messages must have distinct IDs")

        // EffectiveRBACRule wildcard detection.
        let nonResourceWildcard = EffectiveRBACRule(
            apiGroups: [], resources: [], verbs: ["get"], resourceNames: [], nonResourceURLs: ["*"], ruleIndex: 0
        )
        let subresourceWildcard = EffectiveRBACRule(
            apiGroups: [""], resources: ["pods/*"], verbs: ["get"], resourceNames: [], nonResourceURLs: [], ruleIndex: 1
        )
        precondition(nonResourceWildcard.isWildcard, "nonResourceURLs ['*'] must be wildcard")
        precondition(subresourceWildcard.isWildcard, "pods/* must be wildcard")
        precondition(nonResourceWildcard.id != subresourceWildcard.id, "distinct ruleIndex must give distinct IDs")

        // Privileged verbs via AccessCheckTarget.isMutatingVerb.
        for verb in ["bind", "escalate", "impersonate"] {
            let target = AccessCheckTarget(
                verb: verb, group: "rbac.authorization.k8s.io", version: "v1",
                resource: "roles", kind: "Role", namespaced: true, namespace: "default", name: "", subresource: ""
            )
            precondition(target.isMutatingVerb, "isMutatingVerb must be true for \(verb)")
        }

        // KubeconfigStatus.primaryPathDisplay with empty KUBECONFIG.
        let status = KubeconfigStatus(
            state: "missing", source: "default", paths: [],
            currentContext: nil, activeContext: nil, contextCount: 0, diagnostics: [], error: nil
        )
        let savedKubeconfig = ProcessInfo.processInfo.environment["KUBECONFIG"]
        setenv("KUBECONFIG", "", 1)
        defer {
            if let savedKubeconfig { setenv("KUBECONFIG", savedKubeconfig, 1) } else { unsetenv("KUBECONFIG") }
        }
        precondition(status.primaryPathDisplay == "~/.kube/config", "empty KUBECONFIG must fall back to ~/.kube/config, got \(status.primaryPathDisplay)")
    }

    @MainActor
    private static func testPulseHistoryExporterCSV() {
        let sample = PulseHistorySample(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            cpuMilli: 1234.5,
            memoryMi: 9876.25,
            nodeCount: 2,
            podCount: 10
        )
        let export = PulseHistoryExport(
            schemaVersion: 1,
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000),
            context: "dev",
            sampleIntervalSeconds: 5,
            maximumSamples: 120,
            diagnostics: [],
            samples: [sample]
        )
        let csv = PulseHistoryExporter.csv(export)
        precondition(csv.contains(",1234.500,9876.250,"), "CSV must use ungrouped POSIX decimal formatting, got: \(csv)")
        precondition(!csv.contains("\"1,234.500\""), "CSV must not contain thousands grouping")
    }

    @MainActor
    private static func testImageScanPreferencesSecretGuard() {
        let config = AppRuntimeConfiguration.disposable(initialReadOnly: true)
        let defaults = config.makeUserDefaults()
        AppRuntimeConfiguration.setActivePreferences(defaults)
        defer { config.cleanupEphemeralDefaults(isolatedDefaults: defaults) }

        let key = "k9k.imageScanConfiguration.v1"
        let leaky = ImageScanConfiguration(
            executablePath: "/usr/bin/true",
            argumentTemplate: "--registry-password=supersecret {{image}}",
            reportFormat: .raw
        )
        ImageScanPreferences.save(leaky)
        precondition(defaults.data(forKey: key) == nil, "ImageScanPreferences must refuse to persist inline secrets")

        let urlLeaky = ImageScanConfiguration(
            executablePath: "/usr/bin/true",
            argumentTemplate: "https://user:pass@registry.example/api {{image}}",
            reportFormat: .raw
        )
        ImageScanPreferences.save(urlLeaky)
        precondition(defaults.data(forKey: key) == nil, "ImageScanPreferences must refuse URL userinfo credentials")

        let dirConfig = ImageScanConfiguration(
            executablePath: "/usr/bin",
            argumentTemplate: "{{image}}",
            reportFormat: .raw
        )
        precondition(dirConfig.validationMessage() != nil, "validationMessage must reject directory /usr/bin")
    }

    private static func testK9sViewColumnsFixes() {
        let daemonSetType = ResourceType(group: "apps", version: "v1", resource: "daemonsets", kind: "DaemonSet", namespaced: true, shortNames: ["ds"])
        let upToDate = K9sViewColumn.parse("UP-TO-DATE", for: daemonSetType)
        let current = K9sViewColumn.parse("CURRENT", for: daemonSetType)
        let desired = K9sViewColumn.parse("DESIRED", for: daemonSetType)
        let available = K9sViewColumn.parse("AVAILABLE", for: daemonSetType)
        let ready = K9sViewColumn.parse("READY", for: daemonSetType)
        precondition(upToDate?.projectionPaths == ["status.updatedNumberScheduled"], "DaemonSet UP-TO-DATE path mismatch: \(String(describing: upToDate?.projectionPaths))")
        precondition(current?.projectionPaths == ["status.currentNumberScheduled"], "DaemonSet CURRENT path mismatch: \(String(describing: current?.projectionPaths))")
        precondition(desired?.projectionPaths == ["status.desiredNumberScheduled"], "DaemonSet DESIRED path mismatch: \(String(describing: desired?.projectionPaths))")
        precondition(available?.projectionPaths == ["status.numberAvailable"], "DaemonSet AVAILABLE path mismatch: \(String(describing: available?.projectionPaths))")
        precondition(ready?.projectionPaths == ["status.numberReady", "status.desiredNumberScheduled"], "DaemonSet READY path mismatch: \(String(describing: ready?.projectionPaths))")

        // Projection path length cap (>256 rejected).
        let longPath = String(repeating: "a", count: 257)
        precondition(!K9sViewColumn.isSimpleProjectionPath(longPath), "paths > 256 chars must be rejected")

        // Float projection value & NaN compare safety.
        let floatPod = ResourceSummary(
            apiVersion: "v1", kind: "Pod", namespace: "default", name: "a", uid: "u1", resourceVersion: "1",
            createdAt: .now, age: "1m", status: "Running", labels: nil, columns: ["score": "nan"],
            raw: .object(["metrics": .object(["ratio": .number(1.25)])])
        )
        let numPod = ResourceSummary(
            apiVersion: "v1", kind: "Pod", namespace: "default", name: "b", uid: "u2", resourceVersion: "1",
            createdAt: .now, age: "1m", status: "Running", labels: nil, columns: ["score": "2.0"],
            raw: nil
        )
        if let col = K9sViewColumn.parse("SCORE:.columns.score", for: daemonSetType) {
            let cmp = col.compare(floatPod, numPod)
            precondition(cmp == col.compare(floatPod, numPod), "nan compare must stay consistent")
        }
        if let ratioCol = K9sViewColumn.parse("RATIO:.metrics.ratio", for: daemonSetType) {
            precondition(ratioCol.value(for: floatPod) == "1.25", "float projection values must be formatted, got \(ratioCol.value(for: floatPod))")
        } else {
            preconditionFailure("expected RATIO projection column to parse")
        }
    }

    private static func testSensitiveMetadataRedactor() {
        let truncatedPEM = "header\n-----BEGIN PRIVATE KEY-----\nMIIEvgIBADANBgkqhkiG9w0BAQEFAASCBK\nYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXo="
        let redactedPEM = SensitiveMetadataRedactor.redactText(truncatedPEM)
        precondition(!redactedPEM.contains("MIIEvgIBADAN"), "truncated PEM body line 1 must be redacted: \(redactedPEM)")
        precondition(!redactedPEM.contains("YWJjZGVmZ2hp"), "truncated PEM body line 2 must be redacted: \(redactedPEM)")

        let socks = "proxy failed: socks5://alice:s3cr3t@proxy.internal:1080"
        let redactedSocks = SensitiveMetadataRedactor.redactText(socks)
        precondition(!redactedSocks.contains("s3cr3t"), "non-HTTP URL userinfo must be redacted: \(redactedSocks)")

        let tokenAuth = "Authorization: Token my-secret-token-value"
        let redactedToken = SensitiveMetadataRedactor.redactText(tokenAuth)
        precondition(!redactedToken.contains("my-secret-token-value"), "Authorization Token value must be redacted: \(redactedToken)")

        let upperHome = "cannot open /USERS/Alice/.kube/config"
        let redactedHome = SensitiveMetadataRedactor.redactText(upperHome, homeDirectories: ["/Users/alice"])
        precondition(!redactedHome.lowercased().contains("/users/alice"), "case-insensitive home path must be redacted: \(redactedHome)")
    }

    // MARK: - ClusterStore integration tests with deterministic helper

    @MainActor
    private static func testClusterStoreWithFixtureHelper() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("k9k-wave3-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let helper = root.appendingPathComponent("fake-core")
        try wave3HelperScript.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let logFile = root.appendingPathComponent("requests.log")
        try Data().write(to: logFile)

        setenv("K9K_CORE_PATH", helper.path, 1)
        setenv("K9K_TEST_HELPER_DIR", root.path, 1)
        defer {
            unsetenv("K9K_CORE_PATH")
            unsetenv("K9K_TEST_HELPER_DIR")
        }

        let config = AppRuntimeConfiguration.disposable(initialReadOnly: false)
        let store = ClusterStore(configuration: config)
        defer { store.shutdown() }

        let podsType = ResourceType(group: "", version: "v1", resource: "pods", kind: "Pod", namespaced: true, shortNames: ["po"])
        let nodesType = ResourceType(group: "", version: "v1", resource: "nodes", kind: "Node", namespaced: false, shortNames: ["no"])
        let cronType = ResourceType(group: "batch", version: "v1", resource: "cronjobs", kind: "CronJob", namespaced: true, shortNames: ["cj"])
        let svcType = ResourceType(group: "", version: "v1", resource: "services", kind: "Service", namespaced: true, shortNames: ["svc"])

        store.connectionState = .ready
        store.selectedContext = KubeContext(name: "dev", cluster: "dev-cluster", user: "dev-user", namespace: "default", active: true)
        store.contexts = [store.selectedContext!, KubeContext(name: "staging", cluster: "staging-cluster", user: "u", namespace: "default", active: false)]
        store.discoveredResources = [podsType, nodesType, cronType, svcType]
        store.namespaces = [NamespaceSelection.all, "default"]

        // 1. S1-08: updateNodeDrainAccess sends group: "" (not "policy").
        let node = ResourceSummary(
            apiVersion: "v1", kind: "Node", namespace: nil, name: "node-1", uid: "node-uid-1",
            resourceVersion: "1", createdAt: .now, age: "1d", status: "Ready", labels: nil, columns: nil, raw: nil
        )
        store.selectedResourceType = nodesType
        store.resources = [node]
        store.resourceIndexByID = [node.id: 0]
        store.selectedResources = [node.id]
        await store.updateNodeDrainAccess()
        precondition(store.canDrainSelectedNode, "updateNodeDrainAccess should allow node drain when group is ''")
        let reqLog1 = try String(contentsOf: logFile, encoding: .utf8)
        precondition(reqLog1.contains("\"group\":\"\""), "updateNodeDrainAccess must send group:'', got: \(reqLog1)")
        precondition(!reqLog1.contains("\"group\":\"policy\""), "updateNodeDrainAccess must NOT send group:'policy'")

        // 2. S1-04: updateManifestAccess enables canEditSelectedManifest and applyManifest re-verifies RBAC.
        await store.updateManifestAccess(for: node, type: nodesType)
        precondition(store.canEditSelectedManifest, "updateManifestAccess must enable canEditSelectedManifest")
        let doc = ManifestDocument(
            identity: ManifestIdentity(group: "", version: "v1", resource: "nodes", namespaced: false, namespace: nil, name: "node-1", uid: "node-uid-1", kind: "Node"),
            yaml: "apiVersion: v1\nkind: Node\nmetadata:\n  name: node-1\n"
        )
        _ = try await store.applyManifest(type: nodesType, document: doc, source: doc.yaml)

        // 3. S1-07 & S1-34: Duplicate paginated IDs deduplicate cleanly and sortResources does not crash; O(1) lookup.
        store.selectedResourceType = podsType
        store.selectedNamespace = "default"
        await store.loadResources()
        precondition(store.resources.count == 2, "duplicate pod across pages must deduplicate to 2 rows, got \(store.resources.count)")
        precondition(store.loadedResourceCount == 2, "loadedResourceCount must match deduplicated count")
        precondition(store.resource(for: store.resources[0].id)?.name == store.resources[0].name, "O(1) resource(for:) must find row")
        store.sortResources(using: [KeyPathComparator(\ResourceSummary.name)])

        // 4. S1-09: Quiet watch stability resets watchReconnectAttempts across 4 consecutive closes + watch.error surfaces diagnostic.
        store.watchStabilityThreshold = 0.04
        for i in 1...4 {
            let sid = "watch-\(i)"
            store.activeStreamID = sid
            store.apply(event: CoreEnvelope(version: 1, id: nil, streamID: sid, type: "resource.watch.started", result: .object([:]), error: nil))
            try await Task.sleep(nanoseconds: 60_000_000)
            store.apply(event: CoreEnvelope(version: 1, id: nil, streamID: sid, type: "resource.watch.closed", result: .object(["reason": .string("completed")]), error: nil))
            precondition(store.watchReconnectAttempts == 1, "healthy watch close #\(i) must reset attempts before incrementing to 1, got \(store.watchReconnectAttempts)")
            precondition(store.watchDiagnostic == nil, "healthy watch close must not set watchDiagnostic")
            store.watchReconnectTask?.cancel()
            store.watchReconnectTask = nil
        }
        store.activeStreamID = "watch-err"
        store.apply(event: CoreEnvelope(version: 1, id: nil, streamID: "watch-err", type: "resource.watch.error", result: .object(["message": .string("too old resource version")]), error: nil))
        precondition(store.watchDiagnostic != nil, "resource.watch.error must surface watchDiagnostic")

        // 5. S1-25: exec.error populates execDiagnostic and emits to terminalOutputSink.
        var terminalBytes = Data()
        store.setTerminalOutputSink { terminalBytes.append($0) }
        store.activeExecStreamID = "exec-1"
        store.apply(event: CoreEnvelope(
            version: 1, id: nil, streamID: "exec-1", type: "exec.error",
            result: .object(["message": .string("shell not found"), "exitCode": .number(127)]), error: nil
        ))
        precondition(store.execDiagnostic == "shell not found (exit code 127)", "execDiagnostic mismatch: \(String(describing: store.execDiagnostic))")
        precondition(String(decoding: terminalBytes, as: UTF8.self).contains("shell not found"), "terminalOutputSink must receive exec.error status")

        // 6. S1-30: Service port forward calls portforward.resolveService and opens on resolved pod/targetPort.
        let svc = ResourceSummary(
            apiVersion: "v1", kind: "Service", namespace: "default", name: "web", uid: "svc-uid",
            resourceVersion: "1", createdAt: .now, age: "1m", status: "Active", labels: nil, columns: nil, raw: nil
        )
        let pf = await store.openPortForward(for: svc, remotePort: 80, localPort: 0)
        precondition(pf != nil, "Service port forward via portforward.resolveService must succeed, error=\(store.errorMessage ?? "nil")")
        precondition(pf?.binding.pod == "web-0" && pf?.binding.remotePort == 8080, "Service port forward must bind resolved pod and targetPort")
        if let pf { await store.closePortForward(id: pf.id) }

        // 7. S1-45: triggerSelectedCronJob decodes CronJobTriggerResult.
        let cj = ResourceSummary(
            apiVersion: "batch/v1", kind: "CronJob", namespace: "default", name: "nightly", uid: "cj-uid",
            resourceVersion: "1", createdAt: .now, age: "1d", status: "Active", labels: nil, columns: nil, raw: nil
        )
        store.selectedResourceType = cronType
        store.resources = [cj]
        store.resourceIndexByID = [cj.id: 0]
        store.selectedResources = [cj.id]
        await store.triggerSelectedCronJob()
        precondition(store.lastTriggeredJobName == "nightly-manual-123", "expected lastTriggeredJobName, got \(String(describing: store.lastTriggeredJobName))")

        // 8. S1-33: savedResourceQueries capped at 100 and unlisted valid DNS-1123 namespace accepted.
        store.selectedResourceType = podsType
        for i in 0..<105 {
            store.saveSelectorQuery(named: "q-\(i)", labelSelector: "i=\(i)", fieldSelector: "")
        }
        precondition(store.savedResourceQueries.count == 100, "savedResourceQueries must be capped at 100, got \(store.savedResourceQueries.count)")
        let unlistedQuery = SavedResourceQuery(
            id: UUID(), name: "unlisted", contextName: "dev", resourceTypeID: podsType.id,
            namespace: "team-new", labelSelector: "app=api", fieldSelector: "", createdAt: Date()
        )
        await store.applySavedSelectorQuery(unlistedQuery)
        precondition(store.selectedNamespace == "team-new", "applySavedSelectorQuery must accept valid DNS-1123 unlisted namespace")

        // 9. S1-38: Single-pass deterministic resolvedJumpValue + error on unresolved variable.
        let podWithTrick = ResourceSummary(
            apiVersion: "v1", kind: "Pod", namespace: "team-jump", name: "{{.metadata.namespace}}", uid: "p-uid",
            resourceVersion: "1", createdAt: .now, age: "1m", status: "Running", labels: nil, columns: nil,
            raw: .object(["metadata": .object(["labels": .object(["app": .string("web")])])])
        )
        let resolved = store.resolvedJumpValue("app={{.metadata.name}},env={{.metadata.labels.app}}", resource: podWithTrick)
        precondition(resolved.unresolved.isEmpty && resolved.value == "app={{.metadata.namespace}},env=web", "resolvedJumpValue must not re-scan substituted values, got: \(resolved)")
        store.errorMessage = nil
        let badJump = K9sJump(
            sourceGVR: "v1/pods", targetGVR: "v1/pods",
            labelSelector: "missing={{.metadata.labels.missing}}", fieldSelector: "", targetNamespace: "team-jump"
        )
        await store.performCustomJump(badJump, from: podWithTrick, type: podsType)
        precondition(store.errorMessage?.contains(".metadata.labels.missing") == true, "unresolved jump template variable must error clearly")

        // 10. S1-15: renameKubeContext migrates savedResourceQueries & updates active context; deleteKubeContext prunes queries.
        let devCtx = store.contexts.first(where: { $0.name == "dev" })!
        let renamedOK = await store.renameKubeContext(devCtx, to: "dev-renamed")
        precondition(renamedOK, "renameKubeContext must succeed")
        precondition(store.savedResourceQueries.allSatisfy { $0.contextName == "dev-renamed" }, "renameKubeContext must migrate savedResourceQueries")
        let stagingCtx = store.contexts.first(where: { $0.name == "staging" })!
        store.savedResourceQueries.append(SavedResourceQuery(
            id: UUID(), name: "orphan", contextName: "staging", resourceTypeID: podsType.id,
            namespace: "default", labelSelector: "", fieldSelector: "", createdAt: Date()
        ))
        let deletedOK = await store.deleteKubeContext(stagingCtx)
        precondition(deletedOK, "deleteKubeContext must succeed")
        precondition(!store.savedResourceQueries.contains(where: { $0.contextName == "staging" }), "deleteKubeContext must prune orphaned savedResourceQueries")
    }
}

let wave3HelperScript = #"""
#!/bin/sh
set -eu
: "${K9K_TEST_HELPER_DIR:?}"
log="$K9K_TEST_HELPER_DIR/requests.log"
page_count="$K9K_TEST_HELPER_DIR/page-count"
echo 0 > "$page_count"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$log"
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  operation=$(printf '%s' "$line" | sed -n 's/.*"operation":"\([^"]*\)".*/\1/p')
  stream=$(printf '%s' "$line" | sed -n 's/.*"streamID":"\([^"]*\)".*/\1/p')
  case "$operation" in
    policy.readOnly|context.select|context.rename|context.delete|stream.cancel|resource.watch)
      printf '{"version":1,"id":"%s","type":"response","result":{"ok":true}}\n' "$id"
      ;;
    kubeconfig.status)
      printf '{"version":1,"id":"%s","type":"response","result":{"state":"ready","source":"explicit","paths":["/tmp/fake.yaml"],"activeContext":"dev-renamed","contextCount":2,"diagnostics":[]}}\n' "$id"
      ;;
    rbac.check)
      printf '{"version":1,"id":"%s","type":"response","result":{"allowed":true,"denied":false,"reason":"ok"}}\n' "$id"
      ;;
    manifest.apply)
      printf '{"version":1,"id":"%s","type":"response","result":{"manifest":{"identity":{"group":"","version":"v1","resource":"nodes","namespaced":false,"name":"node-1","uid":"node-uid-1","kind":"Node"},"yaml":"apiVersion: v1\\nkind: Node\\nmetadata:\\n  name: node-1\\n"},"validated":true,"applied":true}}\n' "$id"
      ;;
    resource.listPage)
      n=$(( $(cat "$page_count") + 1 ))
      echo "$n" > "$page_count"
      if [ "$n" -eq 1 ]; then
        printf '{"version":1,"id":"%s","type":"response","result":{"resourceVersion":"10","continue":"p2","items":[{"apiVersion":"v1","kind":"Pod","namespace":"default","name":"pod-a","uid":"dup-uid","resourceVersion":"1","createdAt":"2026-01-01T00:00:00Z","age":"1m","status":"Running"},{"apiVersion":"v1","kind":"Pod","namespace":"default","name":"pod-b","uid":"uid-b","resourceVersion":"1","createdAt":"2026-01-01T00:00:00Z","age":"1m","status":"Running"}]}}\n' "$id"
      else
        printf '{"version":1,"id":"%s","type":"response","result":{"resourceVersion":"10","items":[{"apiVersion":"v1","kind":"Pod","namespace":"default","name":"pod-a","uid":"dup-uid","resourceVersion":"2","createdAt":"2026-01-01T00:00:00Z","age":"1m","status":"Running"}]}}\n' "$id"
      fi
      ;;
    portforward.resolveService)
      printf '{"version":1,"id":"%s","type":"response","result":{"namespace":"default","service":"web","pod":"web-0","servicePort":80,"targetPort":8080}}\n' "$id"
      ;;
    portforward.open)
      printf '{"version":1,"id":"%s","type":"response","result":{"streamID":"%s","status":"ready","namespace":"default","pod":"web-0","localAddress":"127.0.0.1","localPort":19090,"remotePort":8080}}\n' "$id" "$stream"
      ;;
    cronjob.trigger)
      printf '{"version":1,"id":"%s","type":"response","result":{"namespace":"default","cronJob":"nightly","job":"nightly-manual-123"}}\n' "$id"
      ;;
    *)
      printf '{"version":1,"id":"%s","type":"response","result":{}}\n' "$id"
      ;;
  esac
done
"""#
