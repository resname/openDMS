import Foundation
import Synchronization

/// Another app that keeps everybody else from reading and writing a file, but not forever.
final class WritingApp: Sendable {
    private let limit: TimeInterval
    private let released = DispatchSemaphore(value: 0)
    private let gaveUp = Mutex(false)
    var wasReleasedInTime: Bool { gaveUp.withLock { !$0 } }

    init(limit: TimeInterval = 60) { self.limit = limit }

    func hold(_ url: URL) async {
        await withCheckedContinuation { isHeld in
            Thread.detachNewThread { self.hold(url, isHeld) }
        }
    }

    func release() { released.signal() }

    private func hold(_ url: URL, _ isHeld: CheckedContinuation<Void, Never>) {
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: nil) { _ in
            isHeld.resume()
            let result = released.wait(timeout: .now() + limit)
            gaveUp.withLock { $0 = result == .timedOut }
        }
    }
}
