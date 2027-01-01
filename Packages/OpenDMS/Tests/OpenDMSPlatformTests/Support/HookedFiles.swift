import Foundation
import OpenDMSCore
import Synchronization

/// Calls the test before and after every access to the files. Whatever it throws before a call is
/// the result of the call.
struct HookedFiles: FileStore {
    struct Call: Equatable, Sendable {
        enum Name: String, Sendable { case list, names, entry, requestDownload, sha256, move, createDirectory, sameVolume, flush }
        let name: Name, url: URL
        /// Counted from 1.
        let number: Int
    }

    let base: any FileStore
    var before: @Sendable (Call) throws -> Void = { _ in }
    var after: @Sendable (Call) throws -> Void = { _ in }
    private let count = Counter()
    private final class Counter: Sendable { let value = Mutex(0) }

    init(
        _ base: any FileStore, before: @escaping @Sendable (Call) throws -> Void = { _ in },
        after: @escaping @Sendable (Call) throws -> Void = { _ in }
    ) {
        self.base = base
        self.before = before
        self.after = after
    }

    private func call(_ name: Call.Name, _ url: URL) -> Call {
        Call(name: name, url: url, number: count.value.withLock { $0 += 1; return $0 })
    }
    private func run<Value>(_ name: Call.Name, _ url: URL, _ work: () throws -> Value) throws -> Value {
        let call = call(name, url)
        try before(call)
        let value = try work()
        try after(call)
        return value
    }

    func list(_ directory: URL) throws -> [FileEntry] { try run(.list, directory) { try base.list(directory) } }
    func names(in directory: URL) throws -> [String] { try run(.names, directory) { try base.names(in: directory) } }
    func entry(at url: URL) throws -> FileEntry? { try run(.entry, url) { try base.entry(at: url) } }
    func requestDownload(_ url: URL) throws { try run(.requestDownload, url) { try base.requestDownload(url) } }
    func createDirectory(_ url: URL) throws { try run(.createDirectory, url) { try base.createDirectory(url) } }
    func sameVolume(_ a: URL, _ b: URL) throws -> Bool { try run(.sameVolume, a) { try base.sameVolume(a, b) } }
    func sha256(of url: URL) async throws -> String {
        let call = call(.sha256, url)
        try before(call)
        let value = try await base.sha256(of: url)
        try after(call)
        return value
    }
    func moveExclusively(from: URL, to: URL) async throws {
        let call = call(.move, from)
        try before(call)
        try await base.moveExclusively(from: from, to: to)
        try after(call)
    }
    func flush(_ items: [URL]) async throws {
        let call = call(.flush, items.first ?? URL(filePath: "/"))
        try before(call)
        try await base.flush(items)
        try after(call)
    }
}
