import Foundation
import OpenDMSCore
import Synchronization

/// Reads and moves files together with other apps, and never makes iCloud load anything.
struct CoordinatedAccess: Sendable {
    /// `NSFileCoordinator` blocks its thread while other apps finish their work, so it gets
    /// threads of its own instead of those that all Swift tasks share.
    private let queue = DispatchQueue(label: "CoordinatedAccess", attributes: .concurrent)
    /// Serial, so that it gets a thread even if waiting reads use up all those of `queue`.
    private let limits = DispatchQueue(label: "CoordinatedAccess.limits")
    private let waitLimit: TimeInterval

    /// - Parameter waitLimit: How long a read waits for other apps, in seconds.
    init(waitLimit: TimeInterval = 30) { self.waitLimit = waitLimit }

    // MARK: Reading

    /// Hands the whole content of a regular file to `update`, piece by piece, within one
    /// coordinated read.
    ///
    /// Throws `FileStoreError.notLocal` for a placeholder, and also if another app keeps the file
    /// for too long: everybody takes this error for "try again later", and any other for a
    /// statement about the file. Throws `CancellationError` if the task is cancelled during the
    /// wait. A read that has begun is never interrupted.
    func reduceContent<Result: Sendable>(
        of url: URL, into initial: Result,
        _ update: @escaping @Sendable (inout Result, UnsafeRawBufferPointer) -> Void
    ) async throws -> Result {
        let wait = Wait()
        return try await withTaskCancellationHandler {
            try await onOwnThread {
                // The coordinator would download a placeholder, so it must not even be asked.
                guard let status = try Self.status(of: Self.path(of: url)) else { throw FileStoreError.notFound }
                try Self.checkReadable(status)
                let limit = DispatchWorkItem { wait.giveUp(because: FileStoreError.notLocal) }
                limits.asyncAfter(deadline: .now() + waitLimit, execute: limit)
                defer { limit.cancel() }
                do {
                    return try Self.coordinate(with: wait.coordinator) { coordinator, error, finish in
                        coordinator.coordinate(readingItemAt: url, options: [], error: error) { url in
                            finish(Swift.Result {
                                try wait.end()
                                var result = initial
                                try Self.readContent(ofFileAt: Self.path(of: url)) { update(&result, $0) }
                                return result
                            })
                        }
                    }
                } catch {
                    throw wait.reason ?? error
                }
            }
        } onCancel: {
            wait.giveUp(because: CancellationError())
        }
    }

    /// The time until the coordinator grants access. Either the access begins or somebody gives
    /// up, never both.
    private final class Wait: Sendable {
        private enum State { case waiting, over, givenUp(any Error) }
        private let state = Mutex(State.waiting)
        /// `cancel` may be called on any thread. It also ends a wait that begins later.
        nonisolated(unsafe) let coordinator = NSFileCoordinator()

        /// Why somebody gave up, or `nil`.
        var reason: (any Error)? { state.withLock { if case .givenUp(let reason) = $0 { reason } else { nil } } }

        /// Throws the reason if somebody gave up before.
        func end() throws {
            if !change(to: .over), let reason { throw reason }
        }

        func giveUp(because reason: any Error) { if change(to: .givenUp(reason)) { coordinator.cancel() } }

        private func change(to new: State) -> Bool {
            state.withLock {
                guard case .waiting = $0 else { return false }
                $0 = new
                return true
            }
        }
    }

    static func checkReadable(_ status: stat) throws {
        guard status.isRegularFile else { throw FileStoreError.other(EFTYPE) }
        guard status.isLocal else { throw FileStoreError.notLocal }
    }

    private static func readContent(ofFileAt path: String, _ handle: (UnsafeRawBufferPointer) -> Void) throws {
        // Without O_NONBLOCK, opening a pipe would wait forever.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileStoreError(errno) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FileStoreError(errno) }
        try checkReadable(status)

        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count == 0 { return }
            if count > 0 {
                chunk.withUnsafeBytes { handle(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            } else if errno != EINTR {
                throw FileStoreError(errno)
            }
        }
    }

    // MARK: Threads and coordination

    func onOwnThread<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try Self.withoutDownloads(work) }) }
        }
    }

    /// Makes the system refuse to load placeholders for the current thread. Whatever would
    /// need one fails with EDEADLK, which is `.notLocal`.
    static func withoutDownloads<Value>(_ work: () throws -> Value) throws -> Value {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let before = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard before >= 0, setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw FileStoreError(errno) }
        defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, before) }
        return try work()
    }

    /// Runs one coordinated access. Once the accessor has run, its result counts, whatever
    /// the coordinator reports. An error of the coordinator means that it did not run.
    static func coordinate<Value>(
        with coordinator: NSFileCoordinator = NSFileCoordinator(),
        _ access: (NSFileCoordinator, NSErrorPointer, _ finish: (Result<Value, any Error>) -> Void) -> Void
    ) throws -> Value {
        var result: Result<Value, any Error>?
        var error: NSError?
        access(coordinator, &error) { result = $0 }
        if let result { return try result.get() }
        throw error.map(FileStoreError.init(system:)) ?? .other(EIO)
    }

    // MARK: Paths

    /// Describes a link itself. `nil` if nothing is there.
    static func status(of path: String) throws -> stat? {
        var status = stat()
        if lstat(path, &status) == 0 { return status }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw FileStoreError(errno)
    }

    /// Without a slash at the end, which would make the system follow a symbolic link.
    static func path(of url: URL) throws -> String {
        var path = url.absoluteURL.path(percentEncoded: false)
        // A C string ends at the first null character and would name another file.
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else { throw FileStoreError.other(EINVAL) }
        while path.utf8.count > 1, path.utf8.last == UInt8(ascii: "/") { path.unicodeScalars.removeLast() }
        return path
    }
}
