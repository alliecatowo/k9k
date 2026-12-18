import Foundation

/// Regression tests for issue #37: Retry Now must reconcile an in-flight
/// port-forward reconnect instead of abandoning it.
///
/// A deterministic NDJSON fixture helper stands in for k9k-core. It answers
/// `portforward.open` after a per-attempt delay taken from a plan file and
/// simulates a single fixed local port (127.0.0.1:18080): an open that becomes
/// ready while another stream still holds the port fails as "already in use",
/// and only `stream.cancel` of the holder releases it. Plan outcome `ok`
/// honours a cancel received before readiness (as k9k-core does), `okraw`
/// ignores it (the cancel raced ahead of stream registration), `fail` fails.
/// The trace records open/ready/aborted/fail/busy/cancel/release lines so the
/// test can prove that exactly one stream owns the forward and that every
/// bound port is released.
/// No Kubernetes cluster is involved.
@main
struct PortForwardRetryTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("k9k-port-forward-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let helper = root.appendingPathComponent("fake-core")
        try fixtureHelperScript.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        setenv("K9K_CORE_PATH", helper.path, 1)
        defer {
            unsetenv("K9K_CORE_PATH")
            unsetenv("K9K_PF_DIR")
        }

        try await lateSuccessIsCancelledBeforeRetryOpens(root: root)
        try await lateFailureDoesNotDisturbRetry(root: root)
        try await repeatedRetryOpensOnlyTheLatestAttempt(root: root)
        try await earlyAbortResolvesInFlightOpen(root: root)
        try await stopReleasesOwnedAndInFlightStreams(root: root, outcome: "okraw")
        try await stopReleasesOwnedAndInFlightStreams(root: root, outcome: "ok")
        try await clusterStoreStopByStableIDCancelsLatestStreamAfterReconnectCommit(root: root)
        try await clusterStoreStopByStableIDDiscardsInFlightReconnect(root: root, outcome: "okrawgated")
        try await clusterStoreStopByStableIDDiscardsInFlightReconnect(root: root, outcome: "okgated")
        print("PortForwardRetryTests: all scenarios passed")
    }

    // MARK: Scenarios

    /// The first attempt is still waiting on the helper when Retry Now fires,
    /// and the early abort is lost (it raced ahead of helper registration,
    /// `okraw`). Its late success must be cancelled (port released) before the
    /// retry opens, and only the retry's stream may become the owned forward.
    @MainActor
    static func lateSuccessIsCancelledBeforeRetryOpens(root: URL) async throws {
        let fixture = try Fixture(root: root, name: "late-success", plan: ["1.0 okraw", "0.1 ok"])
        let owner = FixtureForwardOwner()
        defer { owner.client.stop() }

        owner.retryNow()
        try await fixture.waitForTrace(count: 1, "the first open must reach the helper")
        let first = fixture.streams(.open)[0]
        let retry = owner.retryNow()
        await retry.value

        let second = fixture.streams(.open)[1]
        fixture.expectTrace([
            "open:\(first)", "cancel:\(first)", "ready:\(first)", "cancel:\(first)", "release:\(first)",
            "open:\(second)", "ready:\(second)",
        ], "a late success must be cancelled and its port released before Retry Now opens")
        precondition(owner.ownedStreamID == second, "only the retry's stream may own the forward")
        precondition(owner.commits == 1, "exactly one attempt may commit, got \(owner.commits)")
        precondition(owner.failures.isEmpty, "no failure expected, got \(owner.failures)")
        fixture.expectLiveStreams([second])

        await owner.stop()
        fixture.expectLiveStreams([])
    }

    /// A superseded attempt that fails late must not reschedule, overwrite
    /// state, or block the retry's successful open.
    @MainActor
    static func lateFailureDoesNotDisturbRetry(root: URL) async throws {
        let fixture = try Fixture(root: root, name: "late-failure", plan: ["1.0 fail", "0.1 ok"])
        let owner = FixtureForwardOwner()
        defer { owner.client.stop() }

        owner.retryNow()
        try await fixture.waitForTrace(count: 1, "the first open must reach the helper")
        let first = fixture.streams(.open)[0]
        let retry = owner.retryNow()
        await retry.value

        let second = fixture.streams(.open)[1]
        fixture.expectTrace([
            "open:\(first)", "cancel:\(first)", "fail:\(first)", "open:\(second)", "ready:\(second)",
        ], "Retry Now must wait for the in-flight failure, then open once")
        precondition(owner.failures.isEmpty, "a superseded failure must be ignored, got \(owner.failures)")
        precondition(owner.ownedStreamID == second && owner.commits == 1, "the retry must own the forward")
        fixture.expectLiveStreams([second])

        await owner.stop()
        fixture.expectLiveStreams([])
    }

    /// Several Retry Now presses while one open is in flight: intermediate
    /// attempts never reach the helper, the late success is cancelled, and the
    /// final attempt alone owns the forward.
    @MainActor
    static func repeatedRetryOpensOnlyTheLatestAttempt(root: URL) async throws {
        let fixture = try Fixture(root: root, name: "repeated-retry", plan: ["1.0 okraw", "0.2 ok", "0.1 ok"])
        let owner = FixtureForwardOwner()
        defer { owner.client.stop() }

        owner.retryNow()
        try await fixture.waitForTrace(count: 1, "the first open must reach the helper")
        let first = fixture.streams(.open)[0]
        let intermediate = owner.retryNow()
        try await Task.sleep(nanoseconds: 200_000_000)
        let latest = owner.retryNow()
        await latest.value
        await intermediate.value
        await owner.attempts.waitForPendingOpens(owner.key)

        let opens = fixture.streams(.open)
        precondition(opens.count == 2, "only the in-flight and latest attempts may open, got \(opens)")
        let second = opens[1]
        fixture.expectTrace([
            // One early abort only: the second supersede finds it already sent.
            "open:\(first)", "cancel:\(first)", "ready:\(first)", "cancel:\(first)", "release:\(first)",
            "open:\(second)", "ready:\(second)",
        ], "repeated Retry Now must leave exactly one owned forward")
        precondition(owner.ownedStreamID == second && owner.commits == 1, "the latest retry must own the forward")
        precondition(owner.failures.isEmpty, "no failure expected, got \(owner.failures)")
        fixture.expectLiveStreams([second])

        await owner.stop()
        fixture.expectLiveStreams([])
    }

    /// Retry Now while an open is in flight and the helper honours the early
    /// abort: the open resolves as cancelled, never binds the port, and the
    /// retry alone owns the forward.
    @MainActor
    static func earlyAbortResolvesInFlightOpen(root: URL) async throws {
        let fixture = try Fixture(root: root, name: "early-abort", plan: ["1.0 ok", "0.1 ok"])
        let owner = FixtureForwardOwner()
        defer { owner.client.stop() }

        owner.retryNow()
        try await fixture.waitForTrace(count: 1, "the first open must reach the helper")
        let first = fixture.streams(.open)[0]
        await owner.retryNow().value

        let second = fixture.streams(.open)[1]
        fixture.expectTrace([
            "open:\(first)", "cancel:\(first)", "aborted:\(first)", "open:\(second)", "ready:\(second)",
        ], "Retry Now must abort the in-flight open before opening again")
        precondition(owner.ownedStreamID == second && owner.commits == 1, "the retry must own the forward")
        precondition(owner.failures.isEmpty, "an aborted superseded open must not surface a failure, got \(owner.failures)")
        fixture.expectLiveStreams([second])

        await owner.stop()
        fixture.expectLiveStreams([])
    }

    /// Stop while a reconnect is in flight must cancel the owned stream now
    /// and the in-flight stream once it settles, so the local port is free.
    /// `outcome` is `okraw` (early abort lost, late success must be discarded)
    /// or `ok` (early abort honoured, port never bound).
    @MainActor
    static func stopReleasesOwnedAndInFlightStreams(root: URL, outcome: String) async throws {
        let fixture = try Fixture(root: root, name: "stop-\(outcome)", plan: ["0.1 ok", "1.0 \(outcome)"])
        let owner = FixtureForwardOwner()
        defer { owner.client.stop() }

        await owner.retryNow().value
        let first = fixture.streams(.open)[0]
        precondition(owner.ownedStreamID == first, "the first attempt must own the forward")

        // The tunnel drops; the owner keeps the (now dead) stream and reconnects.
        fixture.simulateHelperClosed(first)
        owner.retryNow()
        try await fixture.waitForTrace(count: 4, "the reconnect open must reach the helper")
        let second = fixture.streams(.open)[1]

        await owner.stop()
        await owner.attempts.waitForPendingOpens(owner.key)

        precondition(owner.ownedStreamID == nil && owner.commits == 1, "a stopped forward must not adopt a late stream")
        precondition(owner.failures.isEmpty, "no failure expected, got \(owner.failures)")
        let trace = fixture.trace()
        precondition(trace.contains("cancel:\(first)"), "Stop must cancel the owned stream. trace=\(trace)")
        precondition(trace.contains("cancel:\(second)"), "Stop must abort the in-flight open. trace=\(trace)")
        if outcome == "okraw" {
            precondition(trace.contains("ready:\(second)") && trace.contains("release:\(second)"),
                         "a late success after Stop must be cancelled and release the port. trace=\(trace)")
        } else {
            precondition(trace.contains("aborted:\(second)") && !trace.contains("ready:\(second)"),
                         "an aborted open after Stop must never bind the port. trace=\(trace)")
        }
        fixture.expectLiveStreams([])
    }

    // MARK: ClusterStore integration scenarios

    /// Capturing a forward's stable `ActivePortForward.ID` before a reconnect
    /// commits must still cancel the newly committed stream when Stop runs
    /// afterward, rather than cancelling only the obsolete pre-reconnect stream.
    @MainActor
    static func clusterStoreStopByStableIDCancelsLatestStreamAfterReconnectCommit(root: URL) async throws {
        let fixture = try Fixture(root: root, name: "store-stop-after-commit", plan: ["0.01 okwatch", "0.01 okgated"])
        let store = makeIsolatedStore()
        defer { store.shutdown() }
        guard let opened = await store.openPortForward(for: fixturePod(), remotePort: 8080, localPort: 18080) else {
            preconditionFailure("expected initial port forward to open, error=\(store.errorMessage ?? "nil")")
        }
        precondition(store.activePortForwards.count == 1, "expected 1 active forward, got \(store.activePortForwards.count)")
        let first = opened.streamID
        fixture.expectLiveStreams([first])

        try fixture.triggerDrop(first)
        try await waitUntil("the reconnect open must reach the helper") {
            fixture.streams(.open).count == 2
        }
        let second = fixture.streams(.open)[1]

        precondition(store.activePortForwards.count == 1, "expected forward entry preserved during reconnect")
        let forwardID = store.activePortForwards[0].id
        precondition(store.activePortForwards[0].streamID == first, "expected obsolete streamID before commit")
        precondition(!store.activePortForwards[0].connectionState.isConnected, "expected reconnecting state before commit")

        try fixture.allowOpen(second)
        try await waitUntil("the reconnect must commit the new stream before Stop runs") {
            guard let forward = store.activePortForwards.first(where: { $0.id == forwardID }) else { return false }
            return forward.streamID == second && forward.connectionState.isConnected
        }

        await store.closePortForward(id: forwardID)

        precondition(store.activePortForwards.isEmpty, "Stop must remove the forward")
        precondition(store.errorMessage == nil, "unexpected store error: \(store.errorMessage ?? "")")
        precondition(fixture.streams(.cancel) == [second], "Stop must cancel the latest committed stream, got \(fixture.streams(.cancel))")
        precondition(fixture.streams(.release) == [first, second], "expected both streams released, got \(fixture.streams(.release))")
        fixture.expectLiveStreams([])
    }

    /// Stopping a forward by its stable ID while a reconnect open is in flight
    /// must remove the forward immediately and discard the late open once it
    /// settles, whether the helper honours early abort (`okgated`) or ignores
    /// it (`okrawgated`).
    @MainActor
    static func clusterStoreStopByStableIDDiscardsInFlightReconnect(root: URL, outcome: String) async throws {
        let fixture = try Fixture(root: root, name: "store-stop-inflight-\(outcome)", plan: ["0.01 okwatch", "0.01 \(outcome)"])
        let store = makeIsolatedStore()
        defer { store.shutdown() }
        guard let opened = await store.openPortForward(for: fixturePod(), remotePort: 8080, localPort: 18080) else {
            preconditionFailure("expected initial port forward to open, error=\(store.errorMessage ?? "nil")")
        }
        let first = opened.streamID
        fixture.expectLiveStreams([first])

        try fixture.triggerDrop(first)
        try await waitUntil("the reconnect open must reach the helper") {
            fixture.streams(.open).count == 2
        }
        let second = fixture.streams(.open)[1]

        await store.closePortForward(id: opened.id)
        precondition(store.activePortForwards.isEmpty, "Stop must remove the forward immediately")

        try await waitUntil("Stop must issue early abort for the in-flight reconnect") {
            let cancels = fixture.streams(.cancel)
            return cancels.contains(first) && cancels.contains(second)
        }

        try fixture.allowOpen(second)
        if outcome == "okrawgated" {
            try await waitUntil("late success after Stop must be cancelled and release the port") {
                fixture.streams(.release).contains(second)
            }
            precondition(fixture.streams(.ready).contains(second), "expected late ready before discard, trace=\(fixture.trace())")
            precondition(fixture.streams(.cancel).filter { $0 == second }.count == 2, "expected early abort and discard cancel for \(second), trace=\(fixture.trace())")
        } else {
            try await waitUntil("early abort after Stop must resolve the in-flight open as aborted") {
                fixture.streams(.aborted).contains(second)
            }
            precondition(!fixture.streams(.ready).contains(second), "an aborted open after Stop must never bind the port, trace=\(fixture.trace())")
        }

        precondition(store.activePortForwards.isEmpty, "a stopped forward must not re-appear after late settlement")
        precondition(store.errorMessage == nil, "unexpected store error: \(store.errorMessage ?? "")")
        fixture.expectLiveStreams([])
    }

    /// A store on an ephemeral disposable defaults suite with a clean,
    /// writable starting state, so the host's saved K9k preferences
    /// (`k9k.selectedNamespace`, `k9k.readOnly`) never leak into these
    /// scenarios or become the process's active preferences.
    @MainActor
    private static func makeIsolatedStore() -> ClusterStore {
        let configuration = AppRuntimeConfiguration.disposable(initialReadOnly: false)
        let store = ClusterStore(configuration: configuration)
        precondition(store.isDisposableOnly, "port-forward scenarios must run in a disposable-only store")
        precondition(AppRuntimeConfiguration.activePreferences !== UserDefaults.standard, "active preferences must not be UserDefaults.standard")
        precondition(store.selectedNamespace == "All Namespaces" && !store.isReadOnly, "isolated store must start from clean defaults")
        return store
    }

    private static func fixturePod() -> ResourceSummary {
        ResourceSummary(
            apiVersion: "v1",
            kind: "Pod",
            namespace: "fixture",
            name: "fixture-pod",
            uid: "fixture-pod-uid",
            resourceVersion: "1",
            createdAt: .now,
            age: "1m",
            status: "Running",
            labels: nil,
            columns: nil,
            raw: nil
        )
    }

    @MainActor
    private static func waitUntil(_ message: String, iterations: Int = 400, condition: () -> Bool) async throws {
        for _ in 0..<iterations {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preconditionFailure(message)
    }
}

// MARK: - Owner harness

/// Mirrors how ClusterStore drives PortForwardAttemptCoordinator for one
/// forward: Retry Now supersedes and starts an attempt, commit adopts the
/// stream, discard cancels a stale stream, and Stop relinquishes ownership.
@MainActor
final class FixtureForwardOwner {
    let client = CoreClient()
    let attempts = PortForwardAttemptCoordinator<Int, String>()
    let key = 1
    private(set) var ownedStreamID: String?
    private(set) var commits = 0
    private(set) var failures: [String] = []
    private var retryTask: Task<Void, Never>?

    @discardableResult
    func retryNow() -> Task<Void, Never> {
        retryTask?.cancel()
        let token = attempts.supersede(key)
        let client = client
        let key = key
        let streamID = UUID().uuidString
        let task = Task { [weak self] in
            guard let self else { return }
            await self.attempts.attempt(
                key,
                token: token,
                open: {
                    let response = try await client.request("portforward.open", parameters: .object([
                        "streamID": .string(streamID),
                        "namespace": .string("fixture"),
                        "pod": .string("fixture-pod"),
                        "remotePort": .number(8080),
                        "localPort": .number(18080),
                        "localAddress": .string("127.0.0.1"),
                    ]))
                    guard response.result?.objectValue?["status"]?.stringValue == "ready" else {
                        throw CoreError(code: "fixture", message: "unexpected open response")
                    }
                    return streamID
                },
                abort: {
                    Task { await client.cancel(streamID: streamID) }
                },
                commit: { [weak self] streamID in
                    guard let self else { return false }
                    self.ownedStreamID = streamID
                    self.commits += 1
                    return true
                },
                fail: { [weak self] error in
                    self?.failures.append(error.localizedDescription)
                },
                discard: { streamID in
                    await client.cancel(streamID: streamID)
                }
            )
        }
        retryTask = task
        return task
    }

    func stop() async {
        retryTask?.cancel()
        attempts.relinquish(key)
        if let owned = ownedStreamID {
            ownedStreamID = nil
            await client.cancel(streamID: owned)
        }
    }
}

// MARK: - Fixture helper

struct Fixture {
    enum Event: String { case open, ready, aborted, fail, busy, cancel, release }

    let directory: URL

    init(root: URL, name: String, plan: [String]) throws {
        directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try (plan.joined(separator: "\n") + "\n").write(to: directory.appendingPathComponent("plan"), atomically: true, encoding: .utf8)
        try Data().write(to: directory.appendingPathComponent("trace.log"))
        // Read by the helper process that the next CoreClient launches.
        setenv("K9K_PF_DIR", directory.path, 1)
    }

    func trace() -> [String] {
        ((try? String(contentsOf: directory.appendingPathComponent("trace.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    func streams(_ event: Event) -> [String] {
        trace().compactMap { line in
            line.hasPrefix("\(event.rawValue):") ? String(line.dropFirst(event.rawValue.count + 1)) : nil
        }
    }

    /// Streams that became ready and have not released the local port.
    func liveStreams() -> [String] {
        let released = Set(streams(.release))
        return streams(.ready).filter { !released.contains($0) }
    }

    func expectTrace(_ expected: [String], _ message: String) {
        let actual = trace()
        precondition(actual == expected, "\(message). trace=\(actual), expected=\(expected)")
    }

    func expectLiveStreams(_ expected: [String]) {
        let live = liveStreams()
        precondition(live == expected, "live forwards=\(live), expected=\(expected). trace=\(trace())")
        precondition(streams(.busy).isEmpty, "the local port was bound twice. trace=\(trace())")
    }

    /// Simulates the helper ending a tunnel on its own (pod restart): the
    /// stream is gone and its port is free without a client cancel.
    func simulateHelperClosed(_ streamID: String) {
        let holder = directory.appendingPathComponent("port-18080")
        try? Data().write(to: holder)
        let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent("trace.log"))
        _ = try? handle?.seekToEnd()
        try? handle?.write(contentsOf: Data("release:\(streamID)\n".utf8))
        try? handle?.close()
    }

    func triggerDrop(_ streamID: String) throws {
        try Data().write(to: directory.appendingPathComponent("drop-\(streamID)"))
    }

    func allowOpen(_ streamID: String) throws {
        try Data().write(to: directory.appendingPathComponent("allow-\(streamID)"))
    }

    func waitForTrace(count: Int, _ message: String) async throws {
        for _ in 0..<200 {
            if trace().count >= count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preconditionFailure("\(message). trace=\(trace())")
    }
}

/// POSIX sh fixture. Each request is handled in order; `portforward.open`
/// responds from a background subshell after the planned delay so later
/// requests (including `stream.cancel`) are not blocked behind it.
let fixtureHelperScript = #"""
#!/bin/sh
set -eu
: "${K9K_PF_DIR:?}"
trace="$K9K_PF_DIR/trace.log"
plan="$K9K_PF_DIR/plan"
holder="$K9K_PF_DIR/port-18080"
count="$K9K_PF_DIR/open-count"
echo 0 > "$count"
: >> "$holder"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  operation=$(printf '%s' "$line" | sed -n 's/.*"operation":"\([^"]*\)".*/\1/p')
  stream=$(printf '%s' "$line" | sed -n 's/.*"streamID":"\([^"]*\)".*/\1/p')
  case "$operation" in
    portforward.open)
      n=$(( $(cat "$count") + 1 ))
      echo "$n" > "$count"
      step=$(sed -n "${n}p" "$plan")
      step=${step:-0 fail}
      delay=${step%% *}
      outcome=${step#* }
      printf 'open:%s\n' "$stream" >> "$trace"
      (
        if [ "$outcome" = okgated ] || [ "$outcome" = okrawgated ]; then
          while [ ! -e "$K9K_PF_DIR/allow-$stream" ]; do
            [ -d "$K9K_PF_DIR" ] || exit 0
            sleep 0.01
          done
        else
          sleep "$delay"
        fi
        if { [ "$outcome" = ok ] || [ "$outcome" = okgated ]; } && [ -e "$K9K_PF_DIR/cancelled-$stream" ]; then
          # Like k9k-core: a cancel that reached a registered stream before
          # readiness resolves the open as cancelled without binding the port.
          printf 'aborted:%s\n' "$stream" >> "$trace"
          printf '{"version":1,"id":"%s","type":"response","result":{"streamID":"%s","status":"cancelled"}}\n' "$id" "$stream"
        elif [ "$outcome" = ok ] || [ "$outcome" = okraw ] || [ "$outcome" = okwatch ] || [ "$outcome" = okgated ] || [ "$outcome" = okrawgated ]; then
          if [ -s "$holder" ]; then
            printf 'busy:%s\n' "$stream" >> "$trace"
            printf '{"version":1,"id":"%s","type":"response","error":{"code":"kubernetes_error","message":"127.0.0.1:18080 is already in use"}}\n' "$id"
          else
            printf '%s' "$stream" > "$holder"
            printf 'ready:%s\n' "$stream" >> "$trace"
            printf '{"version":1,"id":"%s","type":"response","result":{"streamID":"%s","status":"ready","namespace":"fixture","pod":"fixture-pod","localAddress":"127.0.0.1","localPort":18080,"remotePort":8080}}\n' "$id" "$stream"
            if [ "$outcome" = okwatch ]; then
              while [ -d "$K9K_PF_DIR" ] && [ ! -e "$K9K_PF_DIR/drop-$stream" ] && [ ! -e "$K9K_PF_DIR/cancelled-$stream" ]; do
                [ -s "$holder" ] && [ "$(cat "$holder")" = "$stream" ] || break
                sleep 0.01
              done
              if [ -e "$K9K_PF_DIR/drop-$stream" ] && [ -s "$holder" ] && [ "$(cat "$holder")" = "$stream" ]; then
                : > "$holder"
                printf 'release:%s\n' "$stream" >> "$trace"
                printf '{"version":1,"streamID":"%s","type":"portforward.closed","result":{"reason":"eof"}}\n' "$stream"
              fi
            fi
          fi
        else
          printf 'fail:%s\n' "$stream" >> "$trace"
          printf '{"version":1,"id":"%s","type":"response","error":{"code":"kubernetes_error","message":"fixture attempt failed"}}\n' "$id"
        fi
      ) &
      ;;
    stream.cancel)
      printf 'cancel:%s\n' "$stream" >> "$trace"
      if [ -s "$holder" ] && [ "$(cat "$holder")" = "$stream" ]; then
        : > "$holder"
        printf 'release:%s\n' "$stream" >> "$trace"
      else
        : > "$K9K_PF_DIR/cancelled-$stream"
      fi
      printf '{"version":1,"id":"%s","type":"response","result":{"streamID":"%s","cancelled":true}}\n' "$id" "$stream"
      ;;
    *)
      printf '{"version":1,"id":"%s","type":"response","result":{}}\n' "$id"
      ;;
  esac
done
wait
"""#
