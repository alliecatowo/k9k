import Foundation

/// The log parameters whose change must reopen the stream.
/// `follow` is deliberately excluded: toggling it only controls scrolling.
struct LogStreamOptions: Equatable, Sendable {
    var containerID: String
    var previous: Bool
    var timestamps: Bool
    var tailLines: Int
    var sinceSeconds: Int?

    init(
        containerID: String = "",
        previous: Bool,
        timestamps: Bool,
        tailLines: Int,
        sinceSeconds: Int?
    ) {
        self.containerID = containerID
        self.previous = previous
        self.timestamps = timestamps
        self.tailLines = tailLines
        self.sinceSeconds = sinceSeconds
    }

    init(previous: Bool, timestamps: Bool, tailLines: Int, sinceSeconds: Int?) {
        self.init(
            containerID: "",
            previous: previous,
            timestamps: timestamps,
            tailLines: tailLines,
            sinceSeconds: sinceSeconds
        )
    }
}

/// Debounces option changes into a single stream reopen, and skips reopens
/// whose options match the stream that is already open.
@MainActor
final class LogStreamReloadScheduler {
    private let delay: Duration
    private var task: Task<Void, Never>?
    private var lastOpened: LogStreamOptions?

    init(delay: Duration = .milliseconds(350)) {
        self.delay = delay
    }

    /// Record the options of a stream that was just opened by other means.
    func markOpened(_ options: LogStreamOptions) {
        lastOpened = options
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func schedule(_ options: LogStreamOptions, open: @escaping @MainActor (LogStreamOptions) async -> Void) {
        cancel()
        guard options != lastOpened else { return }
        let delay = delay
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.lastOpened = options
            await open(options)
        }
    }

    /// Test hook: waits for the pending reopen, if any.
    func waitForPending() async {
        await task?.value
    }
}
