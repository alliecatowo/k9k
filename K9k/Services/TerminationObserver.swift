import Foundation

/// Registers a synchronous `NotificationCenter` observer (`queue: nil`) and
/// detaches it cleanly on invalidation or deallocation without leaking AppKit
/// observer tokens or performing asynchronous hops during main-thread app termination.
/// Off-main notifications dispatch asynchronously to avoid deadlocking test harnesses.
final class TerminationObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var center: NotificationCenter?
    private var token: NSObjectProtocol?
    private var generation: UInt64 = 0

    func observe(
        notificationCenter: NotificationCenter,
        name: Notification.Name,
        onNotify: @escaping @MainActor @Sendable () -> Void
    ) {
        invalidate()

        lock.lock()
        generation &+= 1
        let expectedGeneration = generation
        lock.unlock()

        let newToken = notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    onNotify()
                }
            } else {
                Task { @MainActor in
                    onNotify()
                }
            }
        }

        lock.lock()
        if generation == expectedGeneration {
            center = notificationCenter
            token = newToken
            lock.unlock()
        } else {
            lock.unlock()
            notificationCenter.removeObserver(newToken)
        }
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        let activeCenter = center
        let activeToken = token
        center = nil
        token = nil
        lock.unlock()

        if let activeCenter, let activeToken {
            activeCenter.removeObserver(activeToken)
        }
    }

    deinit {
        invalidate()
    }
}
