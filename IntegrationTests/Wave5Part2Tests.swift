import Foundation

@main
struct Wave5Part2Tests {
    @MainActor
    static func main() {
        testScaleReplicaValidator()
        testExecShellValidator()
        testHostSSHValidation()
        testOCIImageReferenceValidatorAndTargets()
        testRelationshipDirectionFilter()
        testMultiSessionExecIsolation()
        print("Wave5Part2Tests passed")
    }

    private static func makeResource(kind: String, name: String, namespace: String? = "default", raw: JSONValue? = nil) -> ResourceSummary {
        ResourceSummary(
            apiVersion: "v1",
            kind: kind,
            namespace: namespace,
            name: name,
            uid: "uid-\(kind)-\(name)",
            resourceVersion: "1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            age: "1m",
            status: "Running",
            labels: nil,
            columns: nil,
            raw: raw
        )
    }

    // S3-38
    private static func testScaleReplicaValidator() {
        precondition(ScaleReplicaValidator.parse(" 3 ") == 3, "must trim whitespace")
        precondition(ScaleReplicaValidator.parse("0") == 0, "must accept 0")
        precondition(ScaleReplicaValidator.parse(String(Int32.max)) == Int(Int32.max), "must accept Int32.max")
        precondition(ScaleReplicaValidator.parse("-1") == nil, "must reject negatives")
        precondition(ScaleReplicaValidator.parse(String(Int64(Int32.max) + 1)) == nil, "must reject > Int32.max")
        precondition(ScaleReplicaValidator.parse("abc") == nil, "must reject non-numeric")
    }

    // S3-44, S3-59
    private static func testExecShellValidator() {
        precondition(ExecShellValidator.validatedProgram(" /bin/sh ") == "/bin/sh", "must accept /bin/sh")
        precondition(ExecShellValidator.validatedProgram("sh") == "sh", "must accept sh")
        for bad in ["", "   ", "-c", "/bin/sh -c id", "/bin/sh\n"] {
            precondition(ExecShellValidator.validatedProgram(bad) == nil, "ExecShellValidator must reject \(bad.debugDescription)")
        }
    }

    // S3-14
    private static func testHostSSHValidation() {
        precondition(HostSSHValidator.validationMessage(target: "prod-bastion", port: "") == nil, "alias must be valid")
        precondition(HostSSHValidator.validationMessage(target: "ops@prod.example", port: "2222") == nil, "user@host + port must be valid")
        for (badTarget, badPort) in [
            ("ssh://ops@host", ""),
            ("-oProxyCommand=id", ""),
            ("host:2222", ""),
            ("a/b", ""),
            ("host\nbad", ""),
            ("valid-host", "0"),
            ("valid-host", "70000"),
        ] {
            precondition(
                HostSSHValidator.validationMessage(target: badTarget, port: badPort) != nil,
                "HostSSHValidator must reject (\(badTarget.debugDescription), \(badPort.debugDescription))"
            )
        }
    }

    // S3-12
    @MainActor
    private static func testOCIImageReferenceValidatorAndTargets() {
        for good in [
            "nginx",
            "alpine:3.19",
            "ghcr.io/org/app:v1.2.3",
            "localhost:5000/app:latest",
            "reg.example.com:8443/app@sha256:0123456789abcdef",
        ] {
            precondition(OCIImageReferenceValidator.isValid(good), "expected valid OCI image: \(good)")
        }
        for bad in [
            "",
            "-o",
            "file:/etc/passwd",
            "dir:/Users/victim/.ssh",
            "sbom:./sbom.json",
            "oci-dir:/tmp/x",
            "docker-archive:/tmp/a.tar",
            "https://example.com/image",
            "alpine:3.19 extra",
            "alpine:3.19\n",
            "../evil",
        ] {
            precondition(!OCIImageReferenceValidator.isValid(bad), "expected rejected image ref: \(bad.debugDescription)")
        }

        let pod = makeResource(
            kind: "Pod",
            name: "mixed",
            raw: .object([
                "spec": .object([
                    "containers": .array([
                        .object(["name": .string("ok"), "image": .string("nginx:1.27")]),
                        .object(["name": .string("evil"), "image": .string("file:/etc/passwd")]),
                    ]),
                ]),
            ])
        )
        let extracted = ImageScanView.targets(for: pod).map(\.image)
        precondition(extracted == ["nginx:1.27"], "targets(for:) must keep only valid OCI refs, got \(extracted)")
    }

    // S3-34
    private static func testRelationshipDirectionFilter() {
        let podNode = RelationshipNode(id: "pod-1", apiVersion: "v1", kind: "Pod", namespace: "default", name: "web", uid: "u-pod", status: "Running", resolved: true)
        let cmNode = RelationshipNode(id: "cm-1", apiVersion: "v1", kind: "ConfigMap", namespace: "default", name: "cfg", uid: "u-cm", status: nil, resolved: true)
        let svcNode = RelationshipNode(id: "svc-1", apiVersion: "v1", kind: "Service", namespace: "default", name: "web-svc", uid: "u-svc", status: nil, resolved: true)
        let depNode = RelationshipNode(id: "dep-1", apiVersion: "apps/v1", kind: "Deployment", namespace: "default", name: "web-dep", uid: "u-dep", status: nil, resolved: true)
        let rsNode = RelationshipNode(id: "rs-1", apiVersion: "apps/v1", kind: "ReplicaSet", namespace: "default", name: "web-rs", uid: "u-rs", status: nil, resolved: true)

        let edges = [
            RelationshipEdge(from: "pod-1", to: "cm-1", relation: "uses"),
            RelationshipEdge(from: "svc-1", to: "pod-1", relation: "routes"),
            RelationshipEdge(from: "dep-1", to: "rs-1", relation: "owner"),
        ]
        let nodes = [podNode, cmNode, svcNode, depNode, rsNode]

        let cmGraph = RelationshipGraph(rootID: "cm-1", nodes: nodes, edges: edges, warnings: [], truncated: false, maxDepth: 2)
        precondition(RelationshipDirectionFilter.edges(in: cmGraph, relations: ["uses"], direction: .outgoing).isEmpty, "ConfigMap must not show Pod under Uses")
        precondition(RelationshipDirectionFilter.edges(in: cmGraph, relations: ["uses"], direction: .incoming).map(\.from) == ["pod-1"], "ConfigMap must show Pod under Used by")

        let podGraph = RelationshipGraph(rootID: "pod-1", nodes: nodes, edges: edges, warnings: [], truncated: false, maxDepth: 2)
        precondition(RelationshipDirectionFilter.edges(in: podGraph, relations: ["routes"], direction: .outgoing).isEmpty, "Pod must not show Service under Routes to")
        precondition(RelationshipDirectionFilter.edges(in: podGraph, relations: ["routes"], direction: .incoming).map(\.from) == ["svc-1"], "Pod must show Service under Routed by")

        let rsGraph = RelationshipGraph(rootID: "rs-1", nodes: nodes, edges: edges, warnings: [], truncated: false, maxDepth: 2)
        precondition(RelationshipDirectionFilter.edges(in: rsGraph, relations: ["owner", "owns"], direction: .incoming).map(\.from) == ["dep-1"], "ReplicaSet must show Deployment under Owned by")
        precondition(RelationshipDirectionFilter.edges(in: rsGraph, relations: ["owner", "owns"], direction: .outgoing).isEmpty, "ReplicaSet must not show Deployment under Owns")
    }

    // S3-33
    @MainActor
    private static func testMultiSessionExecIsolation() {
        let store = ClusterStore(configuration: AppRuntimeConfiguration(
            isDisposableOnly: true,
            initialKubeconfigPath: nil,
            initialReadOnlyOverride: true,
            ephemeralDefaultsSuiteName: AppRuntimeConfiguration.disposableDefaultsSuitePrefix + UUID().uuidString
        ))
        let s1 = UUID()
        let s2 = UUID()
        var out1 = Data()
        var out2 = Data()

        store.activeExecSessions[s1] = "stream-1"
        store.activeExecSessions[s2] = "stream-2"
        store.setTerminalOutputSink(for: s1) { out1.append($0) }
        store.setTerminalOutputSink(for: s2) { out2.append($0) }

        let stdout1 = CoreEnvelope(version: 1, id: nil, streamID: "stream-1", type: "exec.stdout", result: .object(["dataBase64": .string(Data("one".utf8).base64EncodedString())]), error: nil)
        let err2 = CoreEnvelope(version: 1, id: nil, streamID: "stream-2", type: "exec.error", result: .object(["message": .string("boom"), "exitCode": .number(127)]), error: nil)

        precondition(store.handleExecEvent(stdout1), "session 1 stdout must be handled")
        precondition(store.handleExecEvent(err2), "session 2 error must be handled")

        precondition(String(decoding: out1, as: UTF8.self) == "one", "session 1 output must stay isolated")
        precondition(String(decoding: out2, as: UTF8.self).contains("boom"), "session 2 error must reach sink 2")
        precondition(store.streamID(forExecSession: s1) == "stream-1", "session 2 error must not clear session 1")
        precondition(store.streamID(forExecSession: s2) == nil, "session 2 error must clear session 2")
        precondition(store.diagnostic(forExecSession: s2)?.contains("127") == true, "session 2 diagnostic must include exit code")
        precondition(store.diagnostic(forExecSession: s1) == nil, "session 1 diagnostic must remain nil")

        store.shutdown()
    }
}
