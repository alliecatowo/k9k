import AppKit
import Foundation
import SwiftUI

/// Real macOS headless SwiftUI + AppKit integration harness exercising K9k's
/// actual views, `WorkspaceCommandRouter`, `CommandPaletteMatcher`,
/// `AppRuntimeConfiguration`, `ClusterStore`, and real `k9k-core` against a
/// local loopback TLS fake Kubernetes API server inside an isolated HOME.
///
/// Safety guarantees:
/// - Runs with `NSApplication.shared.setActivationPolicy(.prohibited)` and
///   asserts zero windows are ever created or shown.
/// - Uses explicit disposable-only configuration (`AppRuntimeConfiguration.disposable`)
///   so `UserDefaults.standard` and `$HOME/.kube/config` are never read or modified.
@main
struct MacOSUIHarnessTests {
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
        print("MacOSUIHarnessTests passed")
    }

    @MainActor
    private static func verifyOffscreenLayout<V: View>(_ view: V, width: CGFloat = 1100, height: CGFloat = 760, label: String) {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        precondition(size.width.isFinite && size.height.isFinite, "\(label): non-finite fittingSize \(size)")
        precondition(NSApplication.shared.windows.isEmpty, "\(label): harness unexpectedly opened a window")
    }

    @MainActor
    private static func runAll(serverURL: String, unreachableURL: String, scratch: URL) async throws {
        // Initialize AppKit headlessly with prohibited activation policy so no
        // Dock icon, menu bar takeover, or visible window can ever appear.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        precondition(app.windows.isEmpty, "expected zero windows at harness start")

        // 1. Test explicit disposable-only runtime configuration parsing & path guards.
        let isoHome = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let parsedCLI = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--disposable-only", "--kubeconfig", "/tmp/k9k-preview.yaml", "--read-only"]
        )
        precondition(parsedCLI.isDisposableOnly, "--disposable-only flag not parsed")
        precondition(parsedCLI.initialKubeconfigPath == "/tmp/k9k-preview.yaml", "--kubeconfig flag not parsed")
        precondition(parsedCLI.initialReadOnlyOverride == true, "--read-only flag not parsed")
        precondition(parsedCLI.ephemeralDefaultsSuiteName != nil, "disposable config must allocate ephemeral defaults suite")
        parsedCLI.cleanupEphemeralDefaults()

        let parsedEnv = AppRuntimeConfiguration.fromProcess(
            environment: [
                "K9K_DISPOSABLE_ONLY": "1",
                "K9K_DISPOSABLE_KUBECONFIG": "/tmp/env-preview.yaml",
                "K9K_INITIAL_READ_ONLY": "0",
            ],
            arguments: ["K9k"]
        )
        precondition(parsedEnv.isDisposableOnly && parsedEnv.initialKubeconfigPath == "/tmp/env-preview.yaml" && parsedEnv.initialReadOnlyOverride == false, "env disposable config parsing failed")
        precondition(!parsedEnv.isPathPermitted("\(isoHome)/.kube/config", homeDirectory: isoHome), "must reject HOME/.kube/config")
        precondition(!parsedEnv.isPathPermitted("\(isoHome)/.config/../.kube/config", homeDirectory: isoHome), "must reject .. traversal into HOME/.kube")
        precondition(!parsedEnv.isPathPermitted("/tmp/a.yaml:/tmp/b.yaml", homeDirectory: isoHome), "must reject colon-delimited path list")
        precondition(!parsedEnv.isPathPermitted("~/.kube/config", homeDirectory: isoHome), "must reject ~/.kube/config with explicit homeDirectory")
        precondition(!parsedEnv.isPathPermitted("~/.kube/config"), "must reject ~/.kube/config with process HOME")
        precondition(!parsedEnv.isPathPermitted("~/.kube", homeDirectory: isoHome), "must reject ~/.kube directory itself")
        precondition(!parsedEnv.isPathPermitted("~/sub/../.kube/config", homeDirectory: isoHome), "must reject ~/.. traversal into .kube")
        precondition(parsedEnv.isPathPermitted("~/disposable-ok.yaml", homeDirectory: isoHome), "must permit ~/ path outside .kube")
        precondition(parsedEnv.isPathPermitted("\(isoHome)/.kube-other/config", homeDirectory: isoHome), "must permit sibling directory with .kube prefix")

        let pathGuardDir = scratch.appendingPathComponent("path-guard", isDirectory: true)
        let customHomeDir = pathGuardDir.appendingPathComponent("custom-home", isDirectory: true)
        try FileManager.default.createDirectory(at: customHomeDir, withIntermediateDirectories: true)
        let existingSymlink = pathGuardDir.appendingPathComponent("symlink-to-iso-kube.yaml")
        try FileManager.default.createSymbolicLink(atPath: existingSymlink.path, withDestinationPath: "\(isoHome)/.kube/config")
        let danglingRelSymlink = pathGuardDir.appendingPathComponent("rel-dangling-to-custom-kube.yaml")
        try FileManager.default.createSymbolicLink(atPath: danglingRelSymlink.path, withDestinationPath: "custom-home/.kube/missing.yaml")
        let tildeSymlink = customHomeDir.appendingPathComponent("aliased-kube.yaml")
        try FileManager.default.createSymbolicLink(atPath: tildeSymlink.path, withDestinationPath: ".kube/config")
        precondition(!parsedEnv.isPathPermitted(existingSymlink.path, homeDirectory: isoHome), "must reject symlink to HOME/.kube/config")
        precondition(!parsedEnv.isPathPermitted(danglingRelSymlink.path, homeDirectory: customHomeDir.path), "must reject relative dangling symlink into homeDirectory/.kube")
        precondition(!parsedEnv.isPathPermitted("~/.kube/config", homeDirectory: customHomeDir.path), "must reject ~/.kube/config expanded against explicit homeDirectory")
        precondition(!parsedEnv.isPathPermitted("~/aliased-kube.yaml", homeDirectory: customHomeDir.path), "must reject ~/ symlink resolving into explicit homeDirectory/.kube")
        precondition(parsedEnv.isPathPermitted("~/safe.yaml", homeDirectory: customHomeDir.path), "must permit ~/ path outside explicit homeDirectory/.kube")

        let nonDisposableConfig = AppRuntimeConfiguration(isDisposableOnly: false)
        precondition(nonDisposableConfig.isPathPermitted("~/.kube/config", homeDirectory: customHomeDir.path), "non-disposable mode must permit ~/.kube/config")
        precondition(!nonDisposableConfig.isPathPermitted("/tmp/a.yaml:/tmp/b.yaml", homeDirectory: customHomeDir.path), "non-disposable mode must reject colon-delimited path list")
        parsedEnv.cleanupEphemeralDefaults()

        let missingValueBeforeFlag = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--disposable-only", "--kubeconfig", "--read-only"]
        )
        precondition(missingValueBeforeFlag.isDisposableOnly, "--disposable-only must parse before --kubeconfig --read-only")
        precondition(missingValueBeforeFlag.initialKubeconfigPath == nil, "--kubeconfig --read-only must NOT treat --read-only as kubeconfig path")
        precondition(missingValueBeforeFlag.initialReadOnlyOverride == true, "--read-only after dangling --kubeconfig must still be parsed")
        missingValueBeforeFlag.cleanupEphemeralDefaults()

        let missingValueShortFlag = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--kubeconfig", "-v"]
        )
        precondition(missingValueShortFlag.initialKubeconfigPath == nil, "--kubeconfig -v must NOT treat -v as kubeconfig path")

        let trailingKubeconfig = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--kubeconfig"]
        )
        precondition(trailingKubeconfig.initialKubeconfigPath == nil, "trailing --kubeconfig without value must stay nil")

        let emptyEqualsKubeconfig = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--kubeconfig="]
        )
        precondition(emptyEqualsKubeconfig.initialKubeconfigPath == nil, "empty --kubeconfig= must stay nil")

        let flagEqualsKubeconfig = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--kubeconfig=--read-only"]
        )
        precondition(flagEqualsKubeconfig.initialKubeconfigPath == nil, "--kubeconfig=--read-only must NOT treat flag as path")
        precondition(flagEqualsKubeconfig.initialReadOnlyOverride == nil, "--kubeconfig=--read-only must not falsely trigger --read-only")

        let equalsCLI = AppRuntimeConfiguration.fromProcess(
            environment: [:],
            arguments: ["K9k", "--disposable-only", "--kubeconfig=/tmp/k9k-equals-preview.yaml", "--read-only"]
        )
        precondition(equalsCLI.isDisposableOnly, "--disposable-only with --kubeconfig= failed")
        precondition(equalsCLI.initialKubeconfigPath == "/tmp/k9k-equals-preview.yaml", "--kubeconfig=<path> flag not parsed")
        precondition(equalsCLI.initialReadOnlyOverride == true, "--read-only with --kubeconfig= failed")
        equalsCLI.cleanupEphemeralDefaults()

        let cliOverridesEnv = AppRuntimeConfiguration.fromProcess(
            environment: [
                "K9K_DISPOSABLE_ONLY": "0",
                "K9K_DISPOSABLE_KUBECONFIG": "/tmp/env-should-lose.yaml",
                "K9K_INITIAL_READ_ONLY": "1",
            ],
            arguments: ["K9k", "--disposable-only", "--kubeconfig=/tmp/cli-wins.yaml", "--writable"]
        )
        precondition(cliOverridesEnv.isDisposableOnly, "--disposable-only must override K9K_DISPOSABLE_ONLY=0")
        precondition(cliOverridesEnv.initialKubeconfigPath == "/tmp/cli-wins.yaml", "--kubeconfig= must override K9K_DISPOSABLE_KUBECONFIG")
        precondition(cliOverridesEnv.initialReadOnlyOverride == false, "--writable must override K9K_INITIAL_READ_ONLY=1")
        cliOverridesEnv.cleanupEphemeralDefaults()

        let cliSpaceOverridesEnv = AppRuntimeConfiguration.fromProcess(
            environment: [
                "K9K_DISPOSABLE_KUBECONFIG": "/tmp/env-should-lose.yaml",
                "K9K_INITIAL_READ_ONLY": "0",
            ],
            arguments: ["K9k", "--kubeconfig", "/tmp/cli-space-wins.yaml", "--read-only"]
        )
        precondition(cliSpaceOverridesEnv.initialKubeconfigPath == "/tmp/cli-space-wins.yaml", "--kubeconfig <path> must override K9K_DISPOSABLE_KUBECONFIG")
        precondition(cliSpaceOverridesEnv.initialReadOnlyOverride == true, "--read-only must override K9K_INITIAL_READ_ONLY=0")

        // 2. Test WorkspaceCommandRouter command dispatch, single-consumption, & contextual ⌘F filter routing (U2).
        let router = WorkspaceCommandRouter()
        precondition(router.pendingCommand == nil && router.dispatchCount == 0, "router should start empty")
        precondition(!router.isLogFilterActive && router.activeFilterTarget == .resources && router.filterMenuTitle == "Filter Resources", "router should default to resource filter routing")
        precondition(router.resourceFilterFocusCount == 0 && router.logFilterFocusCount == 0, "filter focus counts should start at zero")
        router.requestFilterFocus()
        precondition(router.resourceFilterFocusCount == 1 && router.logFilterFocusCount == 0, "default requestFilterFocus must target resources only")

        let logFilterScopeA = UUID()
        let logFilterScopeB = UUID()
        router.registerLogFilterScope(logFilterScopeA)
        precondition(router.isLogFilterActive && router.activeFilterTarget == .logs && router.filterMenuTitle == "Filter Log Lines", "registering log scope must switch ⌘F routing to logs")
        router.requestFilterFocus()
        precondition(router.logFilterFocusCount == 1 && router.resourceFilterFocusCount == 1, "active log scope must route requestFilterFocus to logs only")

        router.registerLogFilterScope(logFilterScopeB)
        router.unregisterLogFilterScope(logFilterScopeA)
        precondition(router.isLogFilterActive && router.filterMenuTitle == "Filter Log Lines", "overlapping log scope must remain active until all scopes unregister")
        router.requestFilterFocus()
        precondition(router.logFilterFocusCount == 2 && router.resourceFilterFocusCount == 1, "remaining log scope must keep routing requestFilterFocus to logs")

        router.unregisterLogFilterScope(logFilterScopeB)
        precondition(!router.isLogFilterActive && router.activeFilterTarget == .resources && router.filterMenuTitle == "Filter Resources", "unregistering final log scope must restore resource filter routing")
        router.requestFilterFocus()
        precondition(router.resourceFilterFocusCount == 2 && router.logFilterFocusCount == 2, "restored resource routing must increment resourceFilterFocusCount")

        router.send(.selectInspectorSection(.events))
        precondition(router.dispatchCount == 1 && router.consume() == .selectInspectorSection(.events), "router command mismatch")
        precondition(router.consume() == nil, "consumed command must clear")
        router.send(.openLogs)
        precondition(router.dispatchCount == 2 && router.consume() == .openLogs, "second command mismatch")

        // 3. Test CommandPaletteMatcher keyboard search across contexts, namespaces, actions, and resources.
        let samplePods = ResourceType(group: "", version: "v1", resource: "pods", kind: "Pod", namespaced: true, shortNames: ["po"])
        let sampleDeploys = ResourceType(group: "apps", version: "v1", resource: "deployments", kind: "Deployment", namespaced: true, shortNames: ["deploy"])
        let sampleContexts = [
            KubeContext(name: "restricted", cluster: "local-fake", user: "restricted-user", namespace: "team-a", active: true),
            KubeContext(name: "admin", cluster: "local-fake", user: "admin-user", namespace: "team-a", active: false),
        ]
        let defaultMatches = CommandPaletteMatcher.matches(
            query: "", contexts: sampleContexts, activeContextID: "restricted", isConnected: true,
            namespaces: ["All Namespaces", "team-a"], selectedNamespace: "team-a",
            isReadOnly: true, isPodSelected: true, canNavigateBack: true, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [samplePods, sampleDeploys], k9sAliases: [], resolveAlias: { _ in nil }
        )
        precondition(Set(defaultMatches.map(\.id)).count == defaultMatches.count, "command palette IDs must be unique")
        precondition(defaultMatches.contains(where: { $0.destination == .viewLogs }), "pod selection must surface View Pod Logs in palette")
        precondition(defaultMatches.contains(where: { $0.destination == .toggleReadOnly && $0.title == "Disable Read-only Mode" }), "read-only toggle label must reflect current state")

        let ctxMatches = CommandPaletteMatcher.matches(
            query: "admin", contexts: sampleContexts, activeContextID: "restricted", isConnected: true,
            namespaces: ["All Namespaces", "team-a"], selectedNamespace: "team-a",
            isReadOnly: true, isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [samplePods], k9sAliases: [], resolveAlias: { _ in nil }
        )
        precondition(ctxMatches.contains(where: { $0.id == "ctx:admin" }), "query 'admin' must surface Context: admin")
        let switchingMatches = CommandPaletteMatcher.matches(
            query: "admin", contexts: sampleContexts, activeContextID: "restricted", isConnected: true,
            namespaces: ["All Namespaces", "team-a"], selectedNamespace: "team-a",
            isReadOnly: true, isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [samplePods], k9sAliases: [], resolveAlias: { _ in nil },
            isSwitchingContext: true
        )
        precondition(!switchingMatches.contains(where: { $0.id == "ctx:admin" }), "palette must not offer contexts while a switch is in flight")

        let nsMatches = CommandPaletteMatcher.matches(
            query: "team-a", contexts: sampleContexts, activeContextID: "restricted", isConnected: true,
            namespaces: ["All Namespaces", "team-a"], selectedNamespace: "All Namespaces",
            isReadOnly: false, isPodSelected: false, canNavigateBack: false, canNavigateForward: false,
            recentNavigation: [], discoveredResources: [samplePods], k9sAliases: [], resolveAlias: { _ in nil }
        )
        precondition(nsMatches.contains(where: { $0.destination == .namespace("team-a") }), "query 'team-a' must surface Namespace: team-a")

        // 3b. Verify sidebar titles are unambiguous, concise, and never collide at narrow widths.
        let pairedSidebarTypes: [ResourceType] = [
            ResourceType(group: "", version: "v1", resource: "persistentvolumes", kind: "PersistentVolume", namespaced: false, shortNames: ["pv"]),
            ResourceType(group: "", version: "v1", resource: "persistentvolumeclaims", kind: "PersistentVolumeClaim", namespaced: true, shortNames: ["pvc"]),
            ResourceType(group: "storage.k8s.io", version: "v1", resource: "storageclasses", kind: "StorageClass", namespaced: false, shortNames: ["sc"]),
            ResourceType(group: "rbac.authorization.k8s.io", version: "v1", resource: "roles", kind: "Role", namespaced: true, shortNames: []),
            ResourceType(group: "rbac.authorization.k8s.io", version: "v1", resource: "rolebindings", kind: "RoleBinding", namespaced: true, shortNames: []),
            ResourceType(group: "rbac.authorization.k8s.io", version: "v1", resource: "clusterroles", kind: "ClusterRole", namespaced: false, shortNames: []),
            ResourceType(group: "rbac.authorization.k8s.io", version: "v1", resource: "clusterrolebindings", kind: "ClusterRoleBinding", namespaced: false, shortNames: []),
            ResourceType(group: "networking.k8s.io", version: "v1", resource: "networkpolicies", kind: "NetworkPolicy", namespaced: true, shortNames: ["netpol"]),
            ResourceType(group: "discovery.k8s.io", version: "v1", resource: "endpointslices", kind: "EndpointSlice", namespaced: true, shortNames: []),
            ResourceType(group: "", version: "v1", resource: "serviceaccounts", kind: "ServiceAccount", namespaced: true, shortNames: ["sa"]),
        ]
        let sidebarTitles = pairedSidebarTypes.map { SidebarView.sidebarTitle(for: $0) }
        precondition(Set(sidebarTitles).count == sidebarTitles.count, "sidebar titles must be unique: \(sidebarTitles)")
        for title in sidebarTitles {
            precondition(title.count <= 16, "sidebar title too long for narrow sidebar: '\(title)' (\(title.count) chars)")
        }
        let pvTitle = SidebarView.sidebarTitle(for: pairedSidebarTypes[0])
        let pvcTitle = SidebarView.sidebarTitle(for: pairedSidebarTypes[1])
        precondition(pvTitle != pvcTitle && !pvTitle.hasPrefix("PersistentVolume") && !pvcTitle.hasPrefix("PersistentVolume"), "PV/PVC sidebar titles must stay distinct when narrow: '\(pvTitle)' vs '\(pvcTitle)'")

        // 3c. Verify compact diagnostic presentation deduplicates redundant prose.
        let sampleDiag = OperationalDiagnostic(
            id: "test-sample-diag",
            category: .forbidden,
            title: "Pod Logs Denied",
            explanation: "RBAC forbids pods/log in team-a.",
            recoveryHint: "Switch to a context with pods/log permission or check access.",
            rawDetail: "pods \"web-0\" is forbidden: User \"restricted\" cannot get resource \"pods/log\"",
            accessCheckPrefill: nil,
            suggestedNamespace: nil,
            canRetry: true,
            canSwitchContext: true,
            canChooseKubeconfig: false,
            canSwitchToCurrentLogs: false
        )
        precondition(
            OperationalDiagnosticPresentation.conciseGuidance(for: sampleDiag) == sampleDiag.recoveryHint,
            "conciseGuidance should prioritize actionable recoveryHint"
        )
        precondition(
            OperationalDiagnosticPresentation.supplementalExplanation(for: sampleDiag) == sampleDiag.explanation,
            "supplementalExplanation should preserve distinct explanation for Technical Details"
        )

        // 4. Live offline store + real k9k-core + real SwiftUI view layout verification.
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
          - name: admin-user
            user:
              token: admin-token
          - name: expired-user
            user:
              token: expired-token
          - name: flaky-user
            user:
              token: flaky-token-ui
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
          - name: unreachable
            context:
              cluster: unreachable-cluster
              user: admin-user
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

        let standardReadOnlyBefore = UserDefaults.standard.object(forKey: "k9k.readOnly") as? Bool
        let config = AppRuntimeConfiguration.disposable(initialReadOnly: true)
        let store = ClusterStore(configuration: config)
        defer { store.shutdown() }

        // State A: First-run missing kubeconfig in disposable-only mode
        await store.connect()
        precondition(store.connectionState == .needsKubeconfig && store.isDisposableOnly && store.isReadOnly, "disposable missing initial state mismatch")
        precondition(store.kubeconfigStatus?.source == "disposable", "expected disposable source on empty KUBECONFIG, got \(String(describing: store.kubeconfigStatus?.source))")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (missing/disposable)"
        )
        verifyOffscreenLayout(
            SidebarView(selectedResourceType: .constant(store.selectedResourceType), browseResources: {}).environment(store),
            width: 220, height: 760,
            label: "SidebarView (missing/disposable narrow)"
        )
        verifyOffscreenLayout(
            SidebarView(selectedResourceType: .constant(store.selectedResourceType), browseResources: {}).environment(store),
            width: 260, height: 760,
            label: "SidebarView (missing/disposable)"
        )

        // State A2: Empty kubeconfig (0 contexts)
        await store.reloadKubeconfig(path: emptyPath.path)
        precondition(store.connectionState == .needsKubeconfig && store.kubeconfigStatus?.state == "empty", "expected empty kubeconfig state")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (empty kubeconfig)"
        )

        // State B: Malformed YAML kubeconfig
        await store.reloadKubeconfig(path: invalidPath.path)
        precondition(store.connectionState == .invalidKubeconfig, "expected invalidKubeconfig")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (invalid YAML)"
        )

        // State B2: External (non-loopback) cluster blocked by disposable-only policy
        await store.reloadKubeconfig(path: externalClusterPath.path)
        precondition(store.connectionState == .invalidContext, "expected invalidContext for blocked external cluster")
        precondition(
            store.kubeconfigStatus?.diagnostics.contains(where: { $0.code == "disposable_policy_blocked" }) == true,
            "expected disposable_policy_blocked diagnostic"
        )
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (disposable_policy_blocked)"
        )

        // State C: Unset current-context & broken-ref selection recovery
        await store.reloadKubeconfig(path: multiPersonaPath.path)
        precondition(store.connectionState == .needsContextSelection, "expected needsContextSelection")
        guard let brokenRef = store.contexts.first(where: { $0.name == "broken-ref" }),
              let restricted = store.contexts.first(where: { $0.name == "restricted" }),
              let expired = store.contexts.first(where: { $0.name == "expired" }),
              let unreachable = store.contexts.first(where: { $0.name == "unreachable" }),
              let flaky = store.contexts.first(where: { $0.name == "flaky" }),
              let admin = store.contexts.first(where: { $0.name == "admin" }) else {
            fatalError("expected synthetic contexts")
        }
        await store.selectContext(brokenRef)
        precondition(store.contextSelectionError != nil, "expected inline contextSelectionError")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (broken-ref inline notice)"
        )
        verifyOffscreenLayout(
            KubeconfigContextManagerView(isPresented: .constant(true)).environment(store),
            width: 780, height: 540,
            label: "KubeconfigContextManagerView"
        )

        // State C2: Authentication failed (401 Unauthorized)
        await store.selectContext(expired)
        precondition(store.connectionState == .authenticationFailed, "expected .authenticationFailed for expired token")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (authenticationFailed)"
        )

        // State C3: Cluster unreachable (ECONNREFUSED)
        await store.selectContext(unreachable)
        precondition(store.connectionState == .unreachable && store.connectionDiagnostic?.category == .unreachable, "expected .unreachable for closed loopback port")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (unreachable ECONNREFUSED)"
        )

        // State C4: Transient 503 discovery -> retry reloadKubeconfig -> transient 503 list -> retry loadResources -> recovered browser + ready Read-only sidebar
        await store.selectContext(flaky)
        precondition(store.connectionState == .unreachable && store.connectionDiagnostic?.category == .unavailable, "expected transient 503 discovery unavailable state")
        verifyOffscreenLayout(
            OnboardingRecoveryView(openContextManager: {}).environment(store),
            label: "OnboardingRecoveryView (transient 503)"
        )

        await store.reloadKubeconfig()
        precondition(store.connectionState == .ready && store.connectionDiagnostic == nil, "reloadKubeconfig must recover flaky from .unreachable to .ready")
        precondition(store.selectedContext?.name == "flaky", "flaky context must remain selected after retry recovery")
        precondition(store.resourceListDiagnostic?.category == .unavailable, "expected transient 503 resourceListDiagnostic")
        verifyOffscreenLayout(
            ResourceBrowserView(
                inspectorIsPresented: .constant(true),
                destructiveConfirmation: .constant(false),
                availableColumnWidth: 640
            ).environment(store),
            label: "ResourceBrowserView (transient 503 list diagnostic)"
        )

        await store.loadResources()
        precondition(store.resourceListDiagnostic == nil, "retry loadResources must clear transient 503 resourceListDiagnostic")
        precondition(store.resources.contains(where: { $0.name == "web-0" }), "expected web-0 after transient 503 list recovery")
        precondition(store.connectionState == .ready && store.isReadOnly, "expected .ready state with Read-only active")
        verifyOffscreenLayout(
            ResourceBrowserView(
                inspectorIsPresented: .constant(true),
                destructiveConfirmation: .constant(false),
                availableColumnWidth: 640
            ).environment(store),
            label: "ResourceBrowserView (recovered after 503 retry)"
        )
        verifyOffscreenLayout(
            SidebarView(selectedResourceType: .constant(store.selectedResourceType), browseResources: {}).environment(store),
            width: 220, height: 760,
            label: "SidebarView (ready + read-only narrow)"
        )
        verifyOffscreenLayout(
            SidebarView(selectedResourceType: .constant(store.selectedResourceType), browseResources: {}).environment(store),
            width: 260, height: 760,
            label: "SidebarView (ready + read-only)"
        )

        // State D: Restricted least-privilege persona in Read-only mode
        await store.selectContext(restricted)
        precondition(store.connectionState == .ready, "restricted should connect")
        store.selectedNamespace = "All Namespaces"
        await store.loadResources()
        precondition(store.resourceListDiagnostic?.category == .forbidden, "expected forbidden cluster pods diagnostic")
        verifyOffscreenLayout(
            ResourceBrowserView(
                inspectorIsPresented: .constant(true),
                destructiveConfirmation: .constant(false),
                availableColumnWidth: 640
            ).environment(store),
            label: "ResourceBrowserView (403 cluster pods recovery)"
        )

        _ = store.addCustomNamespace("team-a")
        await store.loadResources()
        guard let restrictedPod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected pod web-0")
        }
        store.selectedResources = [restrictedPod.id]
        await store.loadSelectedResourceSummary(for: restrictedPod.id)
        _ = await store.loadEvents(for: restrictedPod)
        await store.openLogs(for: restrictedPod, container: "web", previous: false, timestamps: true, follow: false)

        for section in ResourceInspectorView.InspectorSection.allCases {
            verifyOffscreenLayout(
                ResourceInspectorView(
                    resource: restrictedPod,
                    type: store.selectedResourceType,
                    events: store.events,
                    isPresented: true,
                    presentationGeneration: 1,
                    section: .constant(section)
                ).environment(store),
                width: 340, height: 760,
                label: "ResourceInspectorView (restricted/\(section.rawValue) narrow)"
            )
            verifyOffscreenLayout(
                ResourceInspectorView(
                    resource: restrictedPod,
                    type: store.selectedResourceType,
                    events: store.events,
                    isPresented: true,
                    presentationGeneration: 1,
                    section: .constant(section)
                ).environment(store),
                width: 420, height: 760,
                label: "ResourceInspectorView (restricted/\(section.rawValue))"
            )
        }
        verifyOffscreenLayout(
            LogStreamView(resource: restrictedPod).environment(store),
            width: 820, height: 500,
            label: "LogStreamView (403 pods/log recovery)"
        )
        verifyOffscreenLayout(
            AccessCheckView(
                initialType: store.selectedResourceType,
                initialResource: restrictedPod,
                prefill: store.logDiagnostic?.accessCheckPrefill
            ).environment(store),
            width: 700, height: 520,
            label: "AccessCheckView (prefilled pods/log)"
        )
        verifyOffscreenLayout(
            EffectiveRBACView(initialResource: nil).environment(store),
            width: 880, height: 700,
            label: "EffectiveRBACView (default User subject)"
        )
        verifyOffscreenLayout(
            EffectiveRBACView(initialResource: restrictedPod).environment(store),
            width: 880, height: 700,
            label: "EffectiveRBACView (Pod initialResource)"
        )
        let sampleServiceAccount = ResourceSummary(
            apiVersion: "v1",
            kind: "ServiceAccount",
            namespace: "team-a",
            name: "web-sa",
            uid: "sa-web-uid",
            resourceVersion: "1",
            createdAt: Date(),
            age: "1m",
            status: "Active",
            labels: nil,
            columns: nil,
            raw: nil
        )
        verifyOffscreenLayout(
            EffectiveRBACView(initialResource: sampleServiceAccount).environment(store),
            width: 880, height: 700,
            label: "EffectiveRBACView (ServiceAccount initialResource)"
        )
        verifyOffscreenLayout(
            CommandPaletteView(isPresented: .constant(true))
                .environment(store)
                .environment(router),
            width: 580, height: 420,
            label: "CommandPaletteView"
        )
        verifyOffscreenLayout(
            CustomNamespaceSheet(isPresented: .constant(true)).environment(store),
            width: 460, height: 280,
            label: "CustomNamespaceSheet"
        )
        verifyOffscreenLayout(
            NavigationHelpView(isPresented: .constant(true)).environment(store),
            width: 660, height: 700,
            label: "NavigationHelpView"
        )
        verifyOffscreenLayout(
            ResourceSelectorsView(isPresented: .constant(true)).environment(store),
            width: 560, height: 460,
            label: "ResourceSelectorsView"
        )

        // State E: Admin persona hydrated inspector, live logs, rollout history, and filter empty state
        await store.selectContext(admin)
        precondition(
            store.selectedResourceType?.gvr == "v1/pods" &&
                !store.canNavigateBack &&
                store.recentResourceNavigation.count == 1 &&
                store.recentResourceNavigation.first?.contextName == "admin",
            "fresh admin context must seed v1/pods entry 0, got \(store.recentResourceNavigation)"
        )
        guard let podsType = store.discoveredResources.first(where: { $0.gvr == "v1/pods" }),
              let deploysType = store.discoveredResources.first(where: { $0.gvr == "apps/v1/deployments" }) else {
            fatalError("expected pods and deployments")
        }
        await store.selectResourceType(podsType)
        await store.loadResources()
        guard let adminPod = store.resources.first(where: { $0.name == "web-0" }) else {
            fatalError("expected admin pod web-0")
        }
        store.selectedResources = [adminPod.id]
        await store.loadSelectedResourceSummary(for: adminPod.id)
        _ = await store.loadEvents(for: adminPod)
        await store.openLogs(for: adminPod, container: "web", previous: false, timestamps: true, follow: false)
        for _ in 0..<40 where store.logLines.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        precondition(router.logFilterFocusCount > 0, "expected non-zero logFilterFocusCount before LogStreamView layout check")
        verifyOffscreenLayout(
            LogStreamView(resource: store.resource(for: adminPod.id) ?? adminPod).environment(store),
            width: 820, height: 500,
            label: "LogStreamView (streamed lines without commandRouter)"
        )
        verifyOffscreenLayout(
            LogStreamView(resource: store.resource(for: adminPod.id) ?? adminPod)
                .environment(store)
                .environment(router),
            width: 820, height: 500,
            label: "LogStreamView (streamed lines with commandRouter)"
        )
        await store.closeLogs()

        // Non-matching browser search filter empty state
        store.searchText = "no-such-pod-name"
        verifyOffscreenLayout(
            ResourceBrowserView(
                inspectorIsPresented: .constant(true),
                destructiveConfirmation: .constant(false),
                availableColumnWidth: 640,
                focusFilterNonce: router.resourceFilterFocusCount
            ).environment(store),
            label: "ResourceBrowserView (no matching filter state)"
        )
        store.searchText = ""

        // Deployment inspector with RolloutHistorySection + U1/U3 verification
        await store.selectResourceType(deploysType)
        await store.loadResources()
        precondition(store.canNavigateBack && !store.canNavigateForward, "Pod -> Deployment in admin must enable Back")
        precondition(
            store.recentResourceNavigation.count == 2 &&
                store.recentResourceNavigation.allSatisfy { $0.contextName == "admin" },
            "admin recentResourceNavigation must stay scoped to admin, got \(store.recentResourceNavigation)"
        )
        let adminPaletteMatches = CommandPaletteMatcher.matches(
            query: "",
            contexts: store.contexts,
            activeContextID: store.selectedContext?.id,
            isConnected: store.connectionState.isConnected,
            namespaces: store.orderedNamespaces,
            selectedNamespace: store.selectedNamespace,
            isReadOnly: store.isReadOnly,
            isPodSelected: store.isSelectedResourcePod,
            canNavigateBack: store.canNavigateBack,
            canNavigateForward: store.canNavigateForward,
            recentNavigation: store.recentResourceNavigation,
            discoveredResources: store.discoveredResources,
            k9sAliases: store.k9sAliases,
            resolveAlias: { store.resourceType(forK9sAlias: $0) }
        )
        precondition(adminPaletteMatches.contains(where: { $0.destination == .back }), "CommandPaletteMatcher must include Go Back after Pod -> Deployment in admin")
        precondition(adminPaletteMatches.contains(where: { $0.title == "Recent: Pod" }), "CommandPaletteMatcher must include Recent: Pod in admin")
        verifyOffscreenLayout(
            NavigationHelpView(isPresented: .constant(true)).environment(store),
            width: 660, height: 700,
            label: "NavigationHelpView (populated admin history)"
        )
        guard let adminDep = store.resources.first(where: { $0.name == "web" }) else {
            fatalError("expected deployment web")
        }
        store.selectedResources = [adminDep.id]
        await store.loadSelectedResourceSummary(for: adminDep.id)
        await store.loadRolloutHistory(for: adminDep, type: deploysType)
        verifyOffscreenLayout(
            ResourceInspectorView(
                resource: store.resource(for: adminDep.id) ?? adminDep,
                type: deploysType,
                events: store.events,
                isPresented: true,
                presentationGeneration: 2,
                section: .constant(.overview)
            ).environment(store),
            width: 420, height: 760,
            label: "ResourceInspectorView (Deployment + RolloutHistorySection)"
        )
        precondition(
            RolloutRevisionInspectionView.readOnlyRollbackGuidance.contains("Cluster → Read-only Mode (⌥⌘L)"),
            "readOnlyRollbackGuidance must reference Cluster → Read-only Mode (⌥⌘L)"
        )
        precondition(
            RolloutRevisionInspectionView.readOnlyRollbackGuidance.contains("Settings (⌘,)"),
            "readOnlyRollbackGuidance must reference Settings (⌘,)"
        )
        precondition(
            !RolloutRevisionInspectionView.readOnlyRollbackGuidance.contains("Resource Actions"),
            "readOnlyRollbackGuidance must not mention unreachable Resource Actions"
        )
        guard let rolloutHistory = store.rolloutHistory,
              let rollbackRevision = rolloutHistory.revisions.first(where: { !$0.active && $0.rollbackEligible }) else {
            fatalError("expected inactive rollback-eligible revision for admin Deployment web")
        }
        precondition(store.isReadOnly, "expected Read-only Mode active before RolloutRevisionInspectionView checks")
        verifyOffscreenLayout(
            RolloutRevisionInspectionView(history: rolloutHistory, revision: rollbackRevision).environment(store),
            width: 540, height: 420,
            label: "RolloutRevisionInspectionView (read-only)"
        )
        store.isReadOnly = false
        verifyOffscreenLayout(
            RolloutRevisionInspectionView(history: rolloutHistory, revision: rollbackRevision).environment(store),
            width: 540, height: 420,
            label: "RolloutRevisionInspectionView (writable)"
        )
        store.isReadOnly = true

        // Synchronous disposable quit cleanup contract (U4) via injected synthetic NotificationCenter.
        do {
            let quitCenter = NotificationCenter()
            let quitConfig = AppRuntimeConfiguration.disposable(initialReadOnly: true)
            guard let quitSuite = quitConfig.validatedDisposableSuiteName else {
                fatalError("disposable configuration must produce a valid disposable suite name")
            }
            defer {
                quitConfig.cleanupEphemeralDefaults()
                AppRuntimeConfiguration.setActivePreferences(store.preferencesStore)
            }
            let quitStore = ClusterStore(configuration: quitConfig, notificationCenter: quitCenter)
            quitStore.selectedNamespace = "team-a"
            precondition(!quitStore.isShutDown && UserDefaults(suiteName: quitSuite)?.persistentDomain(forName: quitSuite)?["k9k.selectedNamespace"] as? String == "team-a", "expected synthetic disposable preference before termination")
            quitCenter.post(name: NSApplication.willTerminateNotification, object: nil)
            precondition(quitStore.isShutDown, "willTerminateNotification must synchronously shut down disposable ClusterStore")
            precondition((UserDefaults(suiteName: quitSuite)?.persistentDomain(forName: quitSuite) ?? [:]).isEmpty, "willTerminateNotification must synchronously remove disposable persistent domain")
            precondition(!AppRuntimeConfiguration.canWriteActivePreferences, "disposable shutdown must seal activePreferences")
        }

        // Final invariants: zero windows opened, personal UserDefaults untouched.
        precondition(app.windows.isEmpty, "harness must never open any visible window")
        let standardReadOnlyAfter = UserDefaults.standard.object(forKey: "k9k.readOnly") as? Bool
        precondition(standardReadOnlyBefore == standardReadOnlyAfter, "disposable harness mutated UserDefaults.standard!")
    }
}
