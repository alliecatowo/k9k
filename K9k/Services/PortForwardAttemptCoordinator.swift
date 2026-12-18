import Foundation

/// Owns the "which open attempt may become the live tunnel" decision for each
/// port forward.
///
/// Cancelling a Swift task does not cancel a `portforward.open` that the helper
/// has already received: `CoreClient` drops the continuation, but the helper
/// still binds the local port and registers the stream. A `stream.cancel` sent
/// before that registration is a no-op because the helper dispatches requests
/// concurrently. The only reliable cleanup is therefore to let every open
/// settle and then cancel its stream if the attempt no longer owns the forward.
///
/// Rules enforced here:
/// - `supersede` starts a new ownership epoch; any earlier attempt is stale.
/// - An open always runs in an unstructured task that cancellation of the
///   caller cannot abandon, so its late result is always observed.
/// - A stale success is handed to `discard`; a stale failure is ignored, so it
///   cannot reschedule retries or overwrite the newer attempt's state.
/// - A new attempt waits for any earlier in-flight open of the same forward
///   (including its discard) before opening, so a fixed local port has been
///   released before it is bound again.
@MainActor
final class PortForwardAttemptCoordinator<Key: Hashable & Sendable, Session: Sendable> {
    private struct PendingOpen {
        let token: UUID
        let task: Task<Void, Never>
        var abort: (@MainActor () -> Void)?
    }

    private var currentTokens: [Key: UUID] = [:]
    private var pendingOpens: [Key: PendingOpen] = [:]

    /// Makes every earlier attempt for `key` stale and returns the new owner token.
    /// An in-flight open is asked to abort early (best effort) so a hung or
    /// slow open does not hold up the newer attempt; its settle-time discard
    /// remains the cleanup guarantee.
    func supersede(_ key: Key) -> UUID {
        let token = UUID()
        currentTokens[key] = token
        abortPendingOpen(key)
        return token
    }

    func isCurrent(_ key: Key, token: UUID) -> Bool {
        currentTokens[key] == token
    }

    /// Stop/close: no in-flight attempt may attach to `key` any more. Pending
    /// opens still settle and discard their own streams.
    func relinquish(_ key: Key) {
        currentTokens.removeValue(forKey: key)
        abortPendingOpen(key)
    }

    func relinquishAll() {
        currentTokens.removeAll()
        for key in Array(pendingOpens.keys) { abortPendingOpen(key) }
    }

    func hasPendingOpen(_ key: Key) -> Bool {
        pendingOpens[key] != nil
    }

    /// Returns once no open for `key` is in flight. Each pending open removes
    /// itself (after any discard) before it finishes, so this loop terminates.
    func waitForPendingOpens(_ key: Key) async {
        while let pending = pendingOpens[key] {
            await pending.task.value
        }
    }

    /// Runs one open attempt for `key` if `token` still owns it after earlier
    /// in-flight opens have settled. `commit` and `fail` run only while `token`
    /// is still current, in the same main-actor turn as that check. `commit`
    /// returning `false` means the target vanished, and the session is discarded.
    /// `abort` is called at most once, only if the attempt is superseded or
    /// relinquished while its open is in flight; it must not block.
    func attempt(
        _ key: Key,
        token: UUID,
        open: @escaping @MainActor () async throws -> Session,
        abort: @escaping @MainActor () -> Void = {},
        commit: @escaping @MainActor (Session) -> Bool,
        fail: @escaping @MainActor (any Error) -> Void,
        discard: @escaping @MainActor (Session) async -> Void
    ) async {
        while isCurrent(key, token: token), let pending = pendingOpens[key] {
            await pending.task.value
        }
        guard isCurrent(key, token: token) else { return }

        // Inherits main-actor isolation but not the caller's cancellation.
        let task = Task { @MainActor [weak self] in
            let result: Result<Session, any Error>
            do {
                result = .success(try await open())
            } catch {
                result = .failure(error)
            }
            // Settled: an abort is pointless now, and `fail` may reschedule
            // (superseding this token) before the entry is removed.
            self?.clearAbort(key, token: token)
            let owned = self?.isCurrent(key, token: token) ?? false
            switch result {
            case let .success(session):
                if !owned || !commit(session) {
                    await discard(session)
                }
            case let .failure(error):
                if owned { fail(error) }
            }
            self?.finishPendingOpen(key, token: token)
        }
        // The task cannot start before this synchronous registration because
        // both run on the main actor and nothing here suspends in between.
        pendingOpens[key] = PendingOpen(token: token, task: task, abort: abort)
        await task.value
    }

    private func abortPendingOpen(_ key: Key) {
        guard let pending = pendingOpens[key],
              !isCurrent(key, token: pending.token),
              let abort = pending.abort else { return }
        pendingOpens[key]?.abort = nil
        abort()
    }

    private func clearAbort(_ key: Key, token: UUID) {
        if pendingOpens[key]?.token == token {
            pendingOpens[key]?.abort = nil
        }
    }

    private func finishPendingOpen(_ key: Key, token: UUID) {
        if pendingOpens[key]?.token == token {
            pendingOpens.removeValue(forKey: key)
        }
    }
}
