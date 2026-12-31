import Foundation

@main
struct Wave5Part1Tests {
    static func main() throws {
        try testManifestCreatedFilter()
        try testManifestWorkspaceScanHardening()
        try testBoundedFileReader()
        testK9sPluginExecutionPlan()
        try testPodTransferPathValidation()
        try testTarArchiveSafety()
        testPortForwardBindingAndMatching()
        testBenchmarkHistoryAndURLBuilder()
        testNoRedirectDelegate()
        testSyntaxHighlighter()
        print("Wave5Part1Tests passed")
    }

    private static func makeResource(
        kind: String = "Pod",
        name: String = "web-0",
        namespace: String? = "default",
        uid: String = "uid-1",
        raw: JSONValue? = nil
    ) -> ResourceSummary {
        ResourceSummary(
            apiVersion: "v1",
            kind: kind,
            namespace: namespace,
            name: name,
            uid: uid,
            resourceVersion: "1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            age: "1m",
            status: "Running",
            labels: nil,
            columns: nil,
            raw: raw
        )
    }

    // S3-01: ManifestWorkspaceView deletion filter keeps only created == true items.
    private static func testManifestCreatedFilter() throws {
        let created = ManifestDocument(
            identity: ManifestIdentity(group: nil, version: "v1", resource: "configmaps", namespaced: true, namespace: "default", name: "new-cm", uid: "uid-new", kind: "ConfigMap"),
            yaml: "kind: ConfigMap",
            created: true
        )
        let updated = ManifestDocument(
            identity: ManifestIdentity(group: nil, version: "v1", resource: "configmaps", namespaced: true, namespace: "default", name: "existing-cm", uid: "uid-old", kind: "ConfigMap"),
            yaml: "kind: ConfigMap",
            created: false
        )
        let unknown = ManifestDocument(
            identity: ManifestIdentity(group: nil, version: "v1", resource: "configmaps", namespaced: true, namespace: "default", name: "nil-cm", uid: "uid-nil", kind: "ConfigMap"),
            yaml: "kind: ConfigMap",
            created: nil
        )
        let batch = ManifestBatchApplyResult(validated: true, applied: true, items: [created, updated, unknown])
        let removable = ManifestWorkspaceView.createdIdentities(in: batch)
        precondition(removable.count == 1 && removable.first?.uid == "uid-new", "createdIdentities must include only created == true items")
    }

    // S3-21: Symlink cycles, outside symlinks, and .app packages are skipped.
    private static func testManifestWorkspaceScanHardening() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("k9k-w5-scan-\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("ws")
        let outside = base.appendingPathComponent("outside")
        let appPkg = workspace.appendingPathComponent("Fake.app")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: appPkg, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let goodYAML = workspace.appendingPathComponent("good.yaml")
        try Data("kind: ConfigMap\n".utf8).write(to: goodYAML)
        let outsideYAML = outside.appendingPathComponent("secret.yaml")
        try Data("kind: Secret\n".utf8).write(to: outsideYAML)
        let pkgYAML = appPkg.appendingPathComponent("inside.yaml")
        try Data("kind: Pod\n".utf8).write(to: pkgYAML)

        try fm.createSymbolicLink(at: workspace.appendingPathComponent("escape.yaml"), withDestinationURL: outsideYAML)
        try fm.createSymbolicLink(at: workspace.appendingPathComponent("loop"), withDestinationURL: workspace)

        guard let root = try ManifestWorkspaceEntry.scan(url: workspace) else {
            fatalError("expected non-empty workspace")
        }
        let files = root.descendantFiles.map(\.lastPathComponent)
        precondition(files == ["good.yaml"], "scan must skip symlinks, cycles, and packages, got \(files)")
    }

    // S3-36: BoundedFileReader rejects symlinks and oversized files before reading.
    private static func testBoundedFileReader() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("k9k-w5-reader-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let small = dir.appendingPathComponent("small.yaml")
        try Data("ok: true".utf8).write(to: small)
        let read = try BoundedFileReader.readRegularFile(at: small, maxBytes: 16)
        precondition(String(decoding: read, as: UTF8.self) == "ok: true", "expected regular file read")

        let big = dir.appendingPathComponent("big.yaml")
        try Data(repeating: 0x61, count: 64).write(to: big)
        var rejectedBig = false
        do { _ = try BoundedFileReader.readRegularFile(at: big, maxBytes: 16) }
        catch { rejectedBig = true }
        precondition(rejectedBig, "expected oversized file rejection")

        let link = dir.appendingPathComponent("link.yaml")
        try fm.createSymbolicLink(at: link, withDestinationURL: small)
        var rejectedLink = false
        do { _ = try BoundedFileReader.readRegularFile(at: link, maxBytes: 64) }
        catch { rejectedLink = true }
        precondition(rejectedLink, "expected symlink rejection")
    }

    // S3-03..05, S3-63: Direct-exec plugin plan enforces safety & injects context/KUBECONFIG.
    private static func testK9sPluginExecutionPlan() {
        let podType = ResourceType(group: "", version: "v1", resource: "pods", kind: "Pod", namespaced: true, shortNames: ["po"])
        let evilPod = makeResource(name: "web; touch /tmp/pwn", namespace: "prod")
        let ctx = KubeContext(name: "staging", cluster: "staging-cluster", user: "ops", namespace: "prod", active: true)
        let plugin = K9sPlugin(
            name: "Logs",
            scopes: ["pods"],
            shortcut: "l",
            description: "Tail logs",
            command: "/bin/sh",
            args: ["-c", "echo $NAME $NAMESPACE $RESOURCE_NAME $CONTEXT"],
            background: false,
            confirm: true,
            dangerous: false
        )

        if case .success = K9sPluginExecutionPlan.build(plugin: plugin, resource: evilPod, type: podType, context: ctx, kubeconfigPath: "/tmp/kc", isReadOnly: true, isDisposableOnly: false) {
            fatalError("plugin must be blocked in read-only mode")
        }
        if case .success = K9sPluginExecutionPlan.build(plugin: plugin, resource: evilPod, type: podType, context: ctx, kubeconfigPath: "/tmp/kc", isReadOnly: false, isDisposableOnly: true) {
            fatalError("plugin must be blocked in disposable-only mode")
        }
        if case .success = K9sPluginExecutionPlan.build(plugin: plugin, resource: evilPod, type: podType, context: nil, kubeconfigPath: "/tmp/kc", isReadOnly: false, isDisposableOnly: false) {
            fatalError("plugin must require active context")
        }
        let ctrlPod = makeResource(name: "bad\nname", namespace: "prod")
        if case .success = K9sPluginExecutionPlan.build(plugin: plugin, resource: ctrlPod, type: podType, context: ctx, kubeconfigPath: "/tmp/kc", isReadOnly: false, isDisposableOnly: false) {
            fatalError("plugin must reject control characters")
        }

        switch K9sPluginExecutionPlan.build(plugin: plugin, resource: evilPod, type: podType, context: ctx, kubeconfigPath: "/tmp/kc.yaml", isReadOnly: false, isDisposableOnly: false) {
        case .failure(let err):
            fatalError("expected valid direct-exec plan, got \(err.message)")
        case .success(let plan):
            precondition(plan.executableURL.path == "/bin/sh", "expected direct /bin/sh executable")
            precondition(plan.arguments == ["-c", "echo $NAME $NAMESPACE $RESOURCE_NAME $CONTEXT"], "shell args must NOT be interpolated")
            precondition(plan.environment["NAME"] == "web; touch /tmp/pwn", "NAME must be passed via environment")
            precondition(plan.environment["RESOURCE_NAME"] == "pods", "RESOURCE_NAME must be plural resource name")
            precondition(plan.environment["CONTEXT"] == "staging", "CONTEXT must be injected")
            precondition(plan.environment["CLUSTER"] == "staging-cluster", "CLUSTER must be injected")
            precondition(plan.environment["KUBECONFIG"] == "/tmp/kc.yaml", "KUBECONFIG must be injected")
        }

        let echoPlugin = K9sPlugin(
            name: "Direct",
            scopes: ["pods"],
            shortcut: "d",
            description: "Direct exec",
            command: "/bin/echo",
            args: ["$RESOURCE_NAME/$NAME", "$CONTEXT"],
            background: false,
            confirm: false,
            dangerous: false
        )
        switch K9sPluginExecutionPlan.build(plugin: echoPlugin, resource: makeResource(name: "api-1"), type: podType, context: ctx, kubeconfigPath: nil, isReadOnly: false, isDisposableOnly: false) {
        case .failure(let err):
            fatalError("expected valid non-shell plan, got \(err.message)")
        case .success(let plan):
            precondition(plan.arguments == ["pods/api-1", "staging"], "non-shell args should expand placeholders directly")
        }
    }

    // S3-07: PodTransferPath rejects leading '-' and control chars.
    private static func testPodTransferPathValidation() throws {
        let ok = try PodTransferPath.item("/tmp/app.log")
        precondition(ok.parent == "/tmp" && ok.leaf == "app.log", "valid path split failed")

        for bad in ["/tmp/--checkpoint-action=exec=sh", "/-flag/file", "/tmp/bad\nname", "/tmp/../etc/passwd", "/"] {
            var rejected = false
            do { _ = try PodTransferPath.item(bad) }
            catch { rejected = true }
            precondition(rejected, "PodTransferPath.item must reject \(bad)")
        }
    }

    // S3-17..19, S3-45: TarArchive uses 0755 dir mode, clamps pre-1970 mtimes, 0600 temp file,
    // strips ./ prefix, and refuses dangling symlink overwrite.
    private static func testTarArchiveSafety() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("k9k-w5-tar-\(UUID().uuidString)")
        let srcDir = base.appendingPathComponent("bundle")
        let destDir = base.appendingPathComponent("dest")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let fileURL = srcDir.appendingPathComponent("hello.txt")
        try Data("hello world".utf8).write(to: fileURL)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: -86_400)], ofItemAtPath: fileURL.path)

        let archive = try TarArchive.create(from: srcDir, maximumBytes: 1 << 20)
        defer { try? fm.removeItem(at: archive) }

        let perms = (try fm.attributesOfItem(atPath: archive.path)[.posixPermissions] as? NSNumber)?.intValue
        precondition(perms == 0o600, "temp tar archive must be 0600, got \(String(describing: perms))")

        let archiveData = try Data(contentsOf: archive)
        let modeField = String(decoding: archiveData[100..<108].prefix { $0 != 0 }, as: UTF8.self)
        precondition(modeField == "0000755", "directory entry mode must be 0755, got \(modeField)")

        try TarArchive.extract(archive, into: destDir, expectedTopLevel: "bundle", maximumBytes: 1 << 20)
        let extracted = try Data(contentsOf: destDir.appendingPathComponent("bundle/hello.txt"))
        precondition(String(decoding: extracted, as: UTF8.self) == "hello world", "extracted content mismatch")

        // Dangling symlink collision must be refused.
        let dest2 = base.appendingPathComponent("dest2")
        try fm.createDirectory(at: dest2, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: dest2.appendingPathComponent("bundle").path,
            withDestinationPath: base.appendingPathComponent("nonexistent-target").path
        )
        var refusedSymlink = false
        do { try TarArchive.extract(archive, into: dest2, expectedTopLevel: "bundle", maximumBytes: 1 << 20) }
        catch { refusedSymlink = true }
        precondition(refusedSymlink, "extract must refuse dangling symlink overwrite")
    }

    // S3-32, S3-46, S3-76: IPv6 loopback URLs, TLS scheme inference, and Service matching.
    private static func testPortForwardBindingAndMatching() {
        let ipv6 = PortForwardBinding(namespace: "default", pod: "api-0", localAddress: "::1", localPort: 8080, remotePort: 80)
        precondition(ipv6.loopbackHostPort == "[::1]:8080", "IPv6 host must be bracketed")
        precondition(ipv6.loopbackURL?.absoluteString == "http://[::1]:8080", "IPv6 HTTP URL must be valid")

        let tls = PortForwardBinding(namespace: "default", pod: "api-0", localAddress: "::1", localPort: 9443, remotePort: 8443)
        precondition(tls.loopbackURL?.absoluteString == "https://[::1]:9443", "TLS port 8443 should infer https")

        let svc = makeResource(kind: "Service", name: "api", namespace: "default")
        let pod = makeResource(kind: "Pod", name: "api-0", namespace: "default")
        let fwd = ActivePortForward(
            id: UUID(),
            streamID: "s1",
            binding: ipv6,
            connectionState: .connected,
            sourceKind: "Service",
            sourceName: "api",
            sourceNamespace: "default"
        )
        precondition(fwd.matches(resource: svc), "forward must match originating Service")
        precondition(!fwd.matches(resource: pod), "Service forward must not falsely match backing Pod")
    }

    // S3-39, S3-40: Query stripping in history, IPv6 URL builder with query, //evil rejection.
    private static func testBenchmarkHistoryAndURLBuilder() {
        precondition(BenchmarkHistoryStore.isLoopback(" ::1 "), "isLoopback must trim whitespace")
        precondition(BenchmarkHistoryStore.isLoopback("[::1]"), "isLoopback must accept bracketed IPv6")
        precondition(BenchmarkHistoryStore.sanitizedPath("/api/v1?token=secret#frag") == "/api/v1", "sanitizedPath must strip query and fragment")

        let ipv6 = PortForwardBinding(namespace: "default", pod: "api-0", localAddress: "::1", localPort: 8080, remotePort: 80)
        let built = HTTPBenchmarkURLBuilder.build(binding: ipv6, path: "/healthz?ready=1#top")
        precondition(built?.absoluteString == "http://[::1]:8080/healthz?ready=1", "expected IPv6 URL with preserved query, got \(String(describing: built))")
        precondition(HTTPBenchmarkURLBuilder.build(binding: ipv6, path: "//evil.example/x") == nil, "must reject authority-relative path")
    }

    // S3-06: NoRedirectSessionDelegate refuses HTTP redirects.
    private static func testNoRedirectDelegate() {
        let delegate = NoRedirectSessionDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:8080/")!
        let task = session.dataTask(with: url)
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "http://169.254.169.254/"])!
        final class RedirectBox: @unchecked Sendable {
            var request: URLRequest? = URLRequest(url: URL(string: "http://169.254.169.254/")!)
        }
        let box = RedirectBox()
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: box.request!) { req in
            box.request = req
        }
        precondition(box.request == nil, "NoRedirectSessionDelegate must reject redirects")
    }

    // S3-35, S3-57: Linear-time highlighter respects JSON '#' strings, YAML comments, and diff lines.
    private static func testSyntaxHighlighter() {
        let jsonTokens = SyntaxHighlighter.tokenize(##"{"color": "#ff0000"}"##, language: .json)
        precondition(jsonTokens.contains { $0.kind == .key }, "JSON must highlight keys")
        precondition(jsonTokens.contains { $0.kind == .string }, "JSON must highlight strings")
        precondition(!jsonTokens.contains { $0.kind == .comment }, "JSON must NOT treat '#' inside strings as a comment")

        let yamlTokens = SyntaxHighlighter.tokenize("name: '#not-a-comment' # real comment\n", language: .yaml)
        precondition(yamlTokens.contains { $0.kind == .key }, "YAML must highlight key")
        precondition(yamlTokens.contains { $0.kind == .string }, "YAML must highlight quoted string")
        precondition(yamlTokens.contains { $0.kind == .comment }, "YAML must highlight real comment")

        let diffTokens = SyntaxHighlighter.tokenize("--- a\n+++ b\n@@ -1 +1 @@\n-old\n+new\n", language: .diff)
        precondition(diffTokens.filter { $0.kind == .comment }.count == 2, "diff headers must be comment-styled")
        precondition(diffTokens.contains { $0.kind == .keyword }, "diff hunk must be keyword-styled")
        precondition(diffTokens.contains { $0.kind == .deletion }, "diff deletion must be deletion-styled")
        precondition(diffTokens.contains { $0.kind == .addition }, "diff addition must be addition-styled")

        let huge = String(repeating: "\"", count: FeatureLimits.maxSyntaxHighlightBytes + 16)
        precondition(SyntaxHighlighter.tokenize(huge, language: .yaml).isEmpty, "oversized input must skip highlighting cleanly")
    }
}
