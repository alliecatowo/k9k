import Foundation

/// Exercises the app-wide policy gate with a tiny deterministic NDJSON helper.
/// The helper records request order, which proves that each CoreClient writes
/// `policy.readOnly` before it can send its first ordinary operation.
@main
struct CoreClientPolicyTests {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("k9k-core-client-policy-\(UUID().uuidString)", isDirectory: true)
        let helper = directory.appendingPathComponent("fake-core")
        let trace = directory.appendingPathComponent("trace.log")
        let envAudit = directory.appendingPathComponent("env-audit.log")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = #"""
        #!/bin/sh
        set -eu
        : "${K9K_POLICY_TEST_LOG:?}"
        if [ -n "${K9K_ENV_AUDIT_LOG:-}" ]; then
          printf 'disposable=%s|http_proxy=%s|https_proxy=%s|k8s_master=%s|k9s_dir=%s|kubeconfig=%s|xdg=%s\n' \
            "${K9K_DISPOSABLE_ONLY:-}" \
            "${HTTP_PROXY:-}" \
            "${HTTPS_PROXY:-}" \
            "${KUBERNETES_MASTER:-}" \
            "${K9S_CONFIG_DIR:-}" \
            "${KUBECONFIG:-}" \
            "${XDG_CONFIG_HOME:-}" >> "$K9K_ENV_AUDIT_LOG"
        fi
        while IFS= read -r line; do
          case "$line" in
            *'"operation":"policy.readOnly"'*)
              case "$line" in
                *'"enabled":true'*) enabled=true ;;
                *) enabled=false ;;
              esac
              printf 'policy:%s\n' "$enabled" >> "$K9K_POLICY_TEST_LOG"
              ;;
            *)
              operation=$(printf '%s' "$line" | sed -n 's/.*"operation":"\([^"]*\)".*/\1/p')
              printf '%s\n' "$operation" >> "$K9K_POLICY_TEST_LOG"
              ;;
          esac
          id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
          printf '{"version":1,"id":"%s","type":"response","result":{}}\n' "$id"
        done
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        setenv("K9K_CORE_PATH", helper.path, 1)
        setenv("K9K_POLICY_TEST_LOG", trace.path, 1)
        defer {
            unsetenv("K9K_CORE_PATH")
            unsetenv("K9K_POLICY_TEST_LOG")
        }

        try await runAssertions(trace: trace)
        try await runContextAndRBACSyncAssertions(directory: directory)
        try runConfigHomeGateAssertions(scratch: directory)
        try await runDisposableEnvironmentAssertions(envAudit: envAudit, scratch: directory)
        try runModelAndBoundaryContractAssertions()
    }

    /// Pure gate checks against an owned fake account home; nothing here
    /// depends on the host account.
    private static func runConfigHomeGateAssertions(scratch: URL) throws {
        let fakeAccount = scratch.appendingPathComponent("account", isDirectory: true)
        let isolated = scratch.appendingPathComponent("iso", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: fakeAccount.appendingPathComponent(".config/k9s"), withIntermediateDirectories: true)
        try fm.createDirectory(at: isolated, withIntermediateDirectories: true)
        let linkToConfig = scratch.appendingPathComponent("config-link")
        try fm.createSymbolicLink(at: linkToConfig, withDestinationURL: fakeAccount.appendingPathComponent(".config"))
        let linkedParent = scratch.appendingPathComponent("xdg-with-linked-k9s", isDirectory: true)
        try fm.createDirectory(at: linkedParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedParent.appendingPathComponent("k9s"), withDestinationURL: fakeAccount.appendingPathComponent(".config/k9s"))

        let home = fakeAccount.path
        let refused = [
            "\(home)/.config", home, "\(home)/./x/../.config/", "\(home.uppercased())/.config",
            linkToConfig.path, linkedParent.path, "relative/config", "",
        ]
        for candidate in refused {
            precondition(
                !AppRuntimeConfiguration.isDisposableConfigHomePermitted(candidate, accountHome: home),
                "XDG_CONFIG_HOME \(candidate) must be refused in disposable mode"
            )
        }
        precondition(
            AppRuntimeConfiguration.isDisposableConfigHomePermitted(isolated.appendingPathComponent(".config").path, accountHome: home),
            "isolated fixture XDG_CONFIG_HOME must remain permitted"
        )
        precondition(
            !AppRuntimeConfiguration.isDisposableConfigHomePermitted(isolated.appendingPathComponent(".config").path, accountHome: nil),
            "unknown account home must fail closed"
        )
    }

    @MainActor
    private static func runContextAndRBACSyncAssertions(directory: URL) async throws {
        let rbacTrace = directory.appendingPathComponent("rbac-sync-trace.log")
        let previousLog = ProcessInfo.processInfo.environment["K9K_POLICY_TEST_LOG"]
        setenv("K9K_POLICY_TEST_LOG", rbacTrace.path, 1)
        CoreClient.resetApplicationSessionStateForTesting(readOnly: true, disposableOnly: false)
        defer {
            if let previousLog {
                setenv("K9K_POLICY_TEST_LOG", previousLog, 1)
            } else {
                unsetenv("K9K_POLICY_TEST_LOG")
            }
            CoreClient.resetApplicationSessionStateForTesting(readOnly: false, disposableOnly: false)
        }

        let primary = CoreClient()
        let secondary = CoreClient()
        defer {
            primary.stop()
            secondary.stop()
        }

        _ = try await primary.request("kubeconfig.reload", parameters: .object(["path": .string("/tmp/synthetic-personas.yaml")]))
        _ = try await primary.request("context.select", parameters: .object(["name": .string("k9k-ns-scoped")]))
        _ = try await primary.request("rbac.check", parameters: .object(["verb": .string("list"), "gvr": .string("v1/pods"), "namespace": .string("k9k-fixtures")]))
        assertTrace(
            rbacTrace,
            equals: ["policy:true", "kubeconfig.reload", "context.select", "rbac.check"],
            message: "primary helper must sync read-only policy before kubeconfig.reload, context.select, and rbac.check"
        )

        // context.inspect is context-independent: secondary helper syncs policy + kubeconfig but must not call context.select.
        _ = try await secondary.request("context.inspect", parameters: .object(["name": .string("k9k-broken-ref")]))
        assertTrace(
            rbacTrace,
            equals: ["policy:true", "kubeconfig.reload", "context.select", "rbac.check", "policy:true", "kubeconfig.reload", "context.inspect"],
            message: "secondary helper context.inspect must inherit policy and kubeconfig without calling context.select"
        )

        // Context-dependent RBAC operations must synchronize the selected context onto the secondary helper first.
        _ = try await secondary.request("rbac.effective", parameters: .object(["subjectKind": .string("ServiceAccount"), "subjectName": .string("k9k-ns-scoped"), "subjectNamespace": .string("k9k-fixtures")]))
        assertTrace(
            rbacTrace,
            equals: ["policy:true", "kubeconfig.reload", "context.select", "rbac.check", "policy:true", "kubeconfig.reload", "context.inspect", "context.select", "rbac.effective"],
            message: "secondary helper rbac.effective must replay selected context before querying RBAC"
        )

        // Policy + context changes must replay in order before the next rbac.check.
        CoreClient.setApplicationReadOnlyPolicy(false)
        CoreClient.setApplicationSelectedContext("kind-k9k-test")
        _ = try await secondary.request("rbac.check", parameters: .object(["verb": .string("get"), "gvr": .string("v1/pods"), "subresource": .string("log"), "namespace": .string("k9k-fixtures")]))
        assertTrace(
            rbacTrace,
            equals: ["policy:true", "kubeconfig.reload", "context.select", "rbac.check", "policy:true", "kubeconfig.reload", "context.inspect", "context.select", "rbac.effective", "policy:false", "context.select", "rbac.check"],
            message: "secondary helper must replay updated policy and selected context before rbac.check"
        )
    }

    private static func runModelAndBoundaryContractAssertions() throws {
        let decoder = JSONDecoder()

        // Verify credential-free context inspection model decoding for k9k-broken-ref & disposable policy blocks.
        let brokenJSON = #"""
        {
          "context": {"name": "k9k-broken-ref", "cluster": "missing-cluster", "user": "missing-user", "namespace": "k9k-fixtures", "active": false},
          "cluster": {"name": "missing-cluster", "exists": false, "usedBy": ["k9k-broken-ref"]},
          "authInfo": {"name": "missing-user", "exists": false, "usedBy": ["k9k-broken-ref"]},
          "diagnostics": [
            {"code": "cluster_reference_missing", "severity": "error", "message": "Context \"k9k-broken-ref\" references missing cluster \"missing-cluster\"."},
            {"code": "auth_reference_missing", "severity": "error", "message": "Context \"k9k-broken-ref\" references missing user \"missing-user\"."}
          ]
        }
        """#
        let brokenInspection = try decoder.decode(KubeconfigContextInspection.self, from: Data(brokenJSON.utf8))
        precondition(brokenInspection.hasErrors, "k9k-broken-ref inspection must report hasErrors == true")
        precondition(brokenInspection.cluster.name == "missing-cluster" && !brokenInspection.cluster.exists, "expected missing-cluster reference")
        precondition(brokenInspection.authInfo.name == "missing-user" && !brokenInspection.authInfo.exists, "expected missing-user reference")
        precondition(brokenInspection.diagnostics.allSatisfy { $0.symbolName == "exclamationmark.triangle.fill" }, "error diagnostics must use error symbol")

        let healthyJSON = #"""
        {
          "context": {"name": "kind-k9k-test", "cluster": "kind-k9k-test", "user": "kind-k9k-test", "namespace": "k9k-fixtures", "active": true},
          "cluster": {"name": "kind-k9k-test", "exists": true, "usedBy": ["kind-k9k-test"]},
          "authInfo": {"name": "kind-k9k-test", "exists": true, "usedBy": ["kind-k9k-test"]},
          "diagnostics": []
        }
        """#
        let healthyInspection = try decoder.decode(KubeconfigContextInspection.self, from: Data(healthyJSON.utf8))
        precondition(!healthyInspection.hasErrors && healthyInspection.diagnostics.isEmpty, "healthy context inspection must have zero errors")

        // Verify AccessReview decoding across Allowed, Denied, Implicit-deny, and EvaluationError (Unverified) payloads.
        let allowedReview = try decoder.decode(AccessReview.self, from: Data(#"{"allowed":true,"denied":false}"#.utf8))
        precondition(allowedReview.allowed && !allowedReview.denied && allowedReview.evaluationError == nil, "allowed review decode mismatch")

        let deniedReview = try decoder.decode(AccessReview.self, from: Data(#"{"allowed":false,"denied":true,"reason":"RBAC denied"}"#.utf8))
        precondition(!deniedReview.allowed && deniedReview.denied && deniedReview.reason == "RBAC denied", "denied review decode mismatch")

        let unverifiedReview = try decoder.decode(AccessReview.self, from: Data(#"{"allowed":false,"denied":false,"evaluationError":"webhook timeout"}"#.utf8))
        precondition(!unverifiedReview.allowed && !unverifiedReview.denied && unverifiedReview.evaluationError == "webhook timeout", "unverified review decode mismatch")

        // Verify disposable-only kubeconfig path boundary rejects ~/.kube and colon lists while allowing isolated paths.
        let disposable = AppRuntimeConfiguration.disposable()
        defer { disposable.cleanupEphemeralDefaults() }
        let syntheticHome = "/tmp/k9k-synthetic-home-\(UUID().uuidString)"
        precondition(!disposable.isPathPermitted("~/.kube/config", homeDirectory: syntheticHome), "disposable mode must reject ~/.kube/config")
        precondition(!disposable.isPathPermitted("\(syntheticHome)/.kube/config", homeDirectory: syntheticHome), "disposable mode must reject HOME/.kube/config")
        precondition(!disposable.isPathPermitted("\(syntheticHome)/.config/../.kube/config", homeDirectory: syntheticHome), "disposable mode must reject .. traversal into .kube")
        precondition(!disposable.isPathPermitted("/tmp/a.yaml:/tmp/b.yaml", homeDirectory: syntheticHome), "disposable mode must reject colon-delimited path lists")
        precondition(disposable.isPathPermitted("/tmp/k9k-disposable-only-fixture.yaml", homeDirectory: syntheticHome), "disposable mode must permit explicit isolated kubeconfig path")
    }

    @MainActor
    private static func runDisposableEnvironmentAssertions(envAudit: URL, scratch: URL) async throws {
        let originalXDG = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        guard let accountHome = AppRuntimeConfiguration.accountHomeDirectory() else {
            preconditionFailure("getpwuid must report the account home")
        }
        // The helper is a recording shell script; nothing under the account
        // home is read or written.
        setenv("XDG_CONFIG_HOME", "\(accountHome)/.config", 1)
        setenv("K9K_ENV_AUDIT_LOG", envAudit.path, 1)
        setenv("HTTP_PROXY", "http://127.0.0.1:8888", 1)
        setenv("HTTPS_PROXY", "http://127.0.0.1:8889", 1)
        setenv("KUBERNETES_MASTER", "https://api.prod.example.com:6443", 1)
        setenv("K9S_CONFIG_DIR", "/tmp/decoy-k9s", 1)
        setenv("KUBECONFIG", "/tmp/a.yaml:/tmp/b.yaml", 1)
        defer {
            unsetenv("K9K_ENV_AUDIT_LOG")
            unsetenv("HTTP_PROXY")
            unsetenv("HTTPS_PROXY")
            unsetenv("KUBERNETES_MASTER")
            unsetenv("K9S_CONFIG_DIR")
            unsetenv("KUBECONFIG")
            if let originalXDG {
                setenv("XDG_CONFIG_HOME", originalXDG, 1)
            } else {
                unsetenv("XDG_CONFIG_HOME")
            }
            CoreClient.resetApplicationSessionStateForTesting(readOnly: false, disposableOnly: false)
        }

        CoreClient.resetApplicationSessionStateForTesting(readOnly: true, disposableOnly: true)
        let disposableClient = CoreClient()
        defer { disposableClient.stop() }
        _ = try await disposableClient.request("health")

        // Isolated fixture layout must still reach the helper unchanged.
        let isolatedXDG = scratch.appendingPathComponent("iso/.config").path
        setenv("XDG_CONFIG_HOME", isolatedXDG, 1)
        let isolatedClient = CoreClient()
        defer { isolatedClient.stop() }
        _ = try await isolatedClient.request("health")

        // Ordinary mode keeps inheriting XDG_CONFIG_HOME untouched.
        CoreClient.resetApplicationSessionStateForTesting(readOnly: false, disposableOnly: false)
        unsetenv("K9K_DISPOSABLE_ONLY")
        setenv("XDG_CONFIG_HOME", "\(accountHome)/.config", 1)
        let ordinaryClient = CoreClient()
        defer { ordinaryClient.stop() }
        _ = try await ordinaryClient.request("health")

        let envLines = (try? String(contentsOf: envAudit, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        let expected = [
            "disposable=1|http_proxy=|https_proxy=|k8s_master=|k9s_dir=|kubeconfig=|xdg=",
            "disposable=1|http_proxy=|https_proxy=|k8s_master=|k9s_dir=|kubeconfig=|xdg=\(isolatedXDG)",
            "disposable=|http_proxy=http://127.0.0.1:8888|https_proxy=http://127.0.0.1:8889|k8s_master=https://api.prod.example.com:6443|k9s_dir=/tmp/decoy-k9s|kubeconfig=/tmp/a.yaml:/tmp/b.yaml|xdg=\(accountHome)/.config",
        ]
        precondition(
            envLines == expected,
            "disposable CoreClient must set K9K_DISPOSABLE_ONLY=1, strip proxy/master/k9s/multi-path kubeconfig env vars and a personal XDG_CONFIG_HOME, keep an isolated XDG_CONFIG_HOME, and leave ordinary mode unchanged; got: \(envLines)"
        )
    }

    @MainActor
    private static func runAssertions(trace: URL) async throws {
        CoreClient.setApplicationReadOnlyPolicy(true)
        let primary = CoreClient()
        let secondary = CoreClient()
        defer {
            primary.stop()
            secondary.stop()
            CoreClient.setApplicationReadOnlyPolicy(false)
        }

        _ = try await primary.request("health")
        assertTrace(trace, equals: ["policy:true", "health"], message: "a fresh primary helper must receive policy before health")

        _ = try await secondary.request("helm.history")
        assertTrace(trace, equals: ["policy:true", "health", "policy:true", "helm.history"], message: "a fresh secondary helper must receive policy before Helm history")

        CoreClient.setApplicationReadOnlyPolicy(false)
        _ = try await primary.request("discovery.list")
        assertTrace(trace, equals: ["policy:true", "health", "policy:true", "helm.history", "policy:false", "discovery.list"], message: "the next primary operation must replay a changed policy")

        primary.stop()
        CoreClient.setApplicationReadOnlyPolicy(true)
        _ = try await primary.request("resource.listPage")
        assertTrace(trace, equals: ["policy:true", "health", "policy:true", "helm.history", "policy:false", "discovery.list", "policy:true", "resource.listPage"], message: "a relaunched helper must receive policy before its first operation")

        _ = try await secondary.request("exec.open")
        assertTrace(trace, equals: ["policy:true", "health", "policy:true", "helm.history", "policy:false", "discovery.list", "policy:true", "resource.listPage", "policy:true", "exec.open"], message: "an existing secondary helper must replay the latest policy before an interactive operation")
    }

    private static func assertTrace(_ url: URL, equals expected: [String], message: String) {
        let trace = (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        precondition(trace == expected, "\(message). trace=\(trace), expected=\(expected)")
    }
}
