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
          printf 'disposable=%s|http_proxy=%s|https_proxy=%s|k8s_master=%s|k9s_dir=%s|kubeconfig=%s\n' \
            "${K9K_DISPOSABLE_ONLY:-}" \
            "${HTTP_PROXY:-}" \
            "${HTTPS_PROXY:-}" \
            "${KUBERNETES_MASTER:-}" \
            "${K9S_CONFIG_DIR:-}" \
            "${KUBECONFIG:-}" >> "$K9K_ENV_AUDIT_LOG"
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
        try await runDisposableEnvironmentAssertions(envAudit: envAudit)
    }

    @MainActor
    private static func runDisposableEnvironmentAssertions(envAudit: URL) async throws {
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
            CoreClient.resetApplicationSessionStateForTesting(readOnly: false, disposableOnly: false)
        }

        CoreClient.resetApplicationSessionStateForTesting(readOnly: true, disposableOnly: true)
        let disposableClient = CoreClient()
        defer { disposableClient.stop() }
        _ = try await disposableClient.request("health")

        let envLine = (try? String(contentsOf: envAudit, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        precondition(
            envLine == "disposable=1|http_proxy=|https_proxy=|k8s_master=|k9s_dir=|kubeconfig=",
            "disposable CoreClient must set K9K_DISPOSABLE_ONLY=1 and strip proxy/master/k9s/multi-path kubeconfig env vars; got: \(envLine)"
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
