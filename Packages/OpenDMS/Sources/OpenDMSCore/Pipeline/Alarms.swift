import Foundation

/// The times at which the engine has to look again.
struct Alarms {
    enum Name: Hashable, Sendable {
        case scan, recovery, folders, comparison
        /// The model, the Mac or everything can be usable again.
        case model, memory, conditions, pause
        /// A move takes long.
        case move
        case document(DocumentID)
    }

    private let clock: any Clock<Duration>
    private let priority: TaskPriority
    private var tasks: [Name: (number: Int, task: Task<Void, Never>)] = [:]
    private var last = 0
    var count: Int { tasks.count }

    init(clock: any Clock<Duration>, priority: TaskPriority) {
        self.clock = clock
        self.priority = priority
    }

    func isSet(_ name: Name) -> Bool { tasks[name] != nil }

    /// Replaces one with the same name.
    ///
    /// - Parameter ring: Has to call `hasRung` first.
    mutating func set(_ name: Name, after pause: Duration, ring: @escaping @Sendable (Name, _ number: Int) async -> Void) {
        cancel(name)
        last += 1
        tasks[name] = (last, clock.task(after: pause, priority) { [last] in await ring(name, last) })
    }

    mutating func cancel(_ name: Name) { tasks.removeValue(forKey: name)?.task.cancel() }

    mutating func cancelAll(where matches: (Name) -> Bool = { _ in true }) {
        for name in Array(tasks.keys) where matches(name) { cancel(name) }
    }

    /// - Returns: False if it was cancelled or replaced at the last moment.
    mutating func hasRung(_ name: Name, _ number: Int) -> Bool {
        guard tasks[name]?.number == number else { return false }
        tasks[name] = nil
        return true
    }
}

extension Clock where Duration == Swift.Duration {
    fileprivate func task(
        after pause: Duration, _ priority: TaskPriority, _ work: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        // Before the task starts, which can take a while on a busy Mac.
        let end = now.advanced(by: pause)
        return Task(priority: priority) {
            do { try await sleep(until: end, tolerance: nil) } catch { return }
            await work()
        }
    }
}
