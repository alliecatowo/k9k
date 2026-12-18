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
        try runConfigHomeGateAssertions(scratch: directory)
        try await runDisposableEnvironmentAssertions(envAudit: envAudit, scratch: directory)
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
