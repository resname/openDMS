import Foundation

/// Tells any number of listeners. Whoever reads slowly gets only the latest.
///
/// Unchecked, because the lock protects everything that changes.
final class Broadcast<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var listeners: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var latest: Value?

    /// - Parameter initial: Every new listener first gets the latest value. `nil` if there is no such thing.
    init(startingWith initial: Value? = nil) { latest = initial }

    deinit { for listener in listeners.values { listener.finish() } }

    /// A new stream for each listener.
    func stream() -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
            lock.withLock {
                listeners[id] = continuation
                if let latest { continuation.yield(latest) }
            }
        }
    }

    private func remove(_ id: UUID) { lock.withLock { _ = listeners.removeValue(forKey: id) } }

    func send(_ value: Value) {
        lock.withLock {
            if latest != nil { latest = value }
            for listener in listeners.values { listener.yield(value) }
        }
    }
}
