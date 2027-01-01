import Foundation
import Synchronization

/// Ends work that takes too long, and stops waiting for work that does not end.
struct TimeLimit: Sendable {
    struct Exceeded: Error {
        /// Ends when the work does. `nil` if it is over already.
        let rest: Task<Void, Never>?
    }

    /// How long cancelled work may take to end, for example until Vision is done with a page.
    static let patience: TimeInterval = 60

    let clock: any Clock<Duration>
    /// Does not go on while the Mac sleeps, because nobody works then. See `EngineParts.uptime`.
    let uptime: @Sendable () -> TimeInterval

    /// Cancels the work after the limit, or when the own task is cancelled.
    ///
    /// - Throws: `Exceeded`, also if the own task is cancelled and the work does not end. Otherwise the
    ///   error of the work.
    func run<Value: Sendable>(
        _ limit: TimeInterval, _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let start = uptime(), task = Task { try await work() }, race = Race()
        let rest = Task {
            _ = await task.result
            race.finish(.over)
        }
        let isLate = Mutex(false)
        @Sendable func cancel() {
            task.cancel()
            let end = uptime()
            race.keep(Task {
                try? await wait(Self.patience, since: end)
                if !Task.isCancelled { race.finish(.givenUp) }
            })
        }
        race.keep(Task {
            try? await wait(limit, since: start)
            guard !Task.isCancelled else { return }
            isLate.withLock { $0 = true }
            cancel()
        })
        let result = await withTaskCancellationHandler { await race.result() } onCancel: { cancel() }
        guard result == .over else { throw Exceeded(rest: rest) }
        do {
            return try await task.value
        } catch where isLate.withLock({ $0 }) && !Task.isCancelled {
            throw Exceeded(rest: nil)
        }
    }

    private func wait(_ seconds: TimeInterval, since start: TimeInterval) async throws {
        while true {
            let left = seconds - (uptime() - start)
            if left < 0.001 { return }
            try await clock.sleep(for: .seconds(left))
        }
    }
}

/// What comes first: the end of the work, or that of the patience.
private final class Race: Sendable {
    enum Result { case over, givenUp }
    private struct State {
        var result: Result?
        var continuation: CheckedContinuation<Result, Never>?
        var timers: [Task<Void, Never>] = []
    }
    private let state = Mutex(State())

    /// Cancelled as soon as there is a result.
    func keep(_ timer: Task<Void, Never>) {
        let isOver = state.withLock { state in
            if state.result == nil { state.timers.append(timer) }
            return state.result != nil
        }
        if isOver { timer.cancel() }
    }

    func finish(_ result: Result) {
        let (continuation, timers) = state.withLock { state in
            guard state.result == nil else { return (nil as CheckedContinuation<Result, Never>?, [Task<Void, Never>]()) }
            state.result = result
            defer { (state.continuation, state.timers) = (nil, []) }
            return (state.continuation, state.timers)
        }
        for timer in timers { timer.cancel() }
        continuation?.resume(returning: result)
    }

    func result() async -> Result {
        await withCheckedContinuation { continuation in
            let result = state.withLock { state in
                if state.result == nil { state.continuation = continuation }
                return state.result
            }
            if let result { continuation.resume(returning: result) }
        }
    }
}
