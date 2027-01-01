import CryptoKit
import Foundation
import OpenDMSCore
import Synchronization

/// Folders and files in memory. A test plays the user, the scanner and iCloud: it adds, changes
/// and removes files and decides which content is on the Mac and which call fails.
///
/// Uses only the public interface of `OpenDMSCore`, so any test target can include it.
final class FakeFileStore: FileStore {
    enum Call: String, Sendable { case list, names, entry, requestDownload, sha256, move, createDirectory, flush, sameVolume }
    struct Record: Equatable, Sendable {
        let call: Call
        let path: String
    }

    fileprivate struct Item {
        let fileID: UInt64
        /// `nil` for a folder.
        var content: Data?
        var modified: Date
        var isHidden = false, isLocal = true, hasConflict = false
    }
    fileprivate struct Failure {
        let call: Call
        /// `nil` for every item.
        let path: String?
        let error: FileStoreError
        var timesLeft: Int
    }
    fileprivate struct State {
        /// By path, in composed Unicode and without a slash at the end.
        var items: [String: Item] = [:]
        var lastFileID: UInt64 = 0
        var failures: [Failure] = []
        var failingNumber: (number: Int, error: FileStoreError)?
        var calls: [Record] = []
        var beforeCall: (@Sendable (Record) -> Void)?
    }
    private let state = Mutex(State())

    /// - Parameter folders: Exist from the start, with all folders around them.
    init(folders: URL...) {
        for folder in folders { addFolder(folder) }
    }

    // MARK: What the test does

    func addFolder(_ url: URL) {
        state.withLock { state in
            var path = Self.path(of: url)
            while path != "/", !path.isEmpty {
                if state.items[path] == nil { state.add(path, content: nil, modified: .distantPast) }
                path = Self.parent(of: path)
            }
        }
    }

    /// Adds a file, or replaces it by another one with a new file ID.
    func addFile(
        _ url: URL, _ content: String = "content", modified: Date = Date(timeIntervalSinceReferenceDate: 0),
        isLocal: Bool = true, isHidden: Bool = false
    ) {
        state.withLock {
            let path = Self.path(of: url)
            $0.add(path, content: Data(content.utf8), modified: modified)
            $0.items[path]?.isLocal = isLocal
            $0.items[path]?.isHidden = isHidden
        }
    }

    /// Writes more into the same file, like a copy that is still running.
    func grow(_ url: URL, by content: String = "more", modified: Date) {
        change(url) {
            $0.content?.append(Data(content.utf8))
            $0.modified = modified
        }
    }

    /// Only the content comes or goes. Size, date and file ID stay the same, as in iCloud.
    func setLocal(_ isLocal: Bool, _ url: URL) { change(url) { $0.isLocal = isLocal } }
    func setConflict(_ hasConflict: Bool, _ url: URL) { change(url) { $0.hasConflict = hasConflict } }

    /// Takes an item away, with everything in it. The app itself has no way to do this.
    func takeAway(_ url: URL) {
        state.withLock { state in
            for path in state.paths(from: Self.path(of: url)) { state.items[path] = nil }
        }
    }

    /// Lets the next calls of this kind fail, for one item or for all.
    func fail(_ call: Call, at url: URL? = nil, with error: FileStoreError, times: Int = .max) {
        state.withLock {
            $0.failures.append(Failure(call: call, path: url.map(Self.path), error: error, timesLeft: times))
        }
    }

    /// Lets one single call fail, whatever it is. The first call after this one has number 1.
    func failCall(number: Int, with error: FileStoreError) {
        state.withLock { $0.failingNumber = (number, error) }
    }

    /// Runs before every call, for example to let time pass.
    func beforeCalls(_ action: @escaping @Sendable (Record) -> Void) { state.withLock { $0.beforeCall = action } }

    func stopFailing() {
        state.withLock {
            $0.failures = []
            $0.failingNumber = nil
        }
    }

    // MARK: What the test sees

    /// All calls so far, also those that failed.
    var calls: [Record] { state.withLock { $0.calls } }
    /// Paths of all requested downloads, oldest first.
    var requestedDownloads: [String] { calls.filter { $0.call == .requestDownload }.map(\.path) }
    /// The content of every file by its path.
    var contents: [String: Data] { state.withLock { $0.items.compactMapValues(\.content) } }

    static func path(of url: URL) -> String {
        var path = url.absoluteURL.path(percentEncoded: false).precomposedStringWithCanonicalMapping
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    // MARK: FileStore

    func list(_ directory: URL) throws -> [FileEntry] {
        try perform(.list, directory) { state, path in
            try state.names(in: path).compactMap { name in
                let url = directory.appending(path: name, directoryHint: .notDirectory)
                // Like the real one: a single item that cannot be read lets the whole call fail.
                if let error = state.failure(of: .entry, at: Self.path(of: url)) { throw error }
                return try state.entry(at: url)
            }
        }
    }

    func names(in directory: URL) throws -> [String] {
        try perform(.names, directory) { state, path in try state.names(in: path) }
    }

    func entry(at url: URL) throws -> FileEntry? {
        try perform(.entry, url) { state, _ in try state.entry(at: url) }
    }

    /// Only takes note. The content arrives with `setLocal`.
    func requestDownload(_ url: URL) throws {
        try perform(.requestDownload, url) { state, _ in
            guard try state.entry(at: url) != nil else { throw FileStoreError.notFound }
        }
    }

    func sha256(of url: URL) async throws -> String {
        let content = try perform(.sha256, url) { state, path in
            guard let entry = try state.entry(at: url) else { throw FileStoreError.notFound }
            guard let content = state.items[path]?.content else { throw FileStoreError.other(EFTYPE) }
            guard entry.isLocal else { throw FileStoreError.notLocal }
            return content
        }
        return SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    func moveExclusively(from: URL, to: URL) async throws {
        try perform(.move, from) { state, source in
            let target = Self.path(of: to)
            guard try state.entry(at: from) != nil else { throw FileStoreError.notFound }
            if source == target { return }
            try state.requireFree(target)
            for path in state.paths(from: source) {
                state.items[target + path.dropFirst(source.count)] = state.items.removeValue(forKey: path)
            }
        }
    }

    func createDirectory(_ url: URL) throws {
        try perform(.createDirectory, url) { state, path in
            try state.requireFree(path)
            state.add(path, content: nil, modified: .distantPast)
        }
    }

    func flush(_ items: [URL]) async throws {
        for item in items { try perform(.flush, item) { _, _ in } }
    }

    func sameVolume(_ a: URL, _ b: URL) throws -> Bool {
        try perform(.sameVolume, a) { state, _ in
            guard try state.entry(at: a) != nil, try state.entry(at: b) != nil else { throw FileStoreError.notFound }
            return true
        }
    }

    // MARK: Helpers

    private func change(_ url: URL, _ change: (inout Item) -> Void) {
        state.withLock {
            let path = Self.path(of: url)
            guard var item = $0.items[path] else { preconditionFailure("Nothing at \(path)") }
            change(&item)
            $0.items[path] = item
        }
    }

    private func perform<Value: Sendable>(
        _ call: Call, _ url: URL, _ work: (inout State, _ path: String) throws -> Value
    ) throws -> Value {
        let path = Self.path(of: url)
        state.withLock { $0.beforeCall }?(Record(call: call, path: path))
        let result: Result<Value, any Error> = state.withLock { state in
            state.calls.append(Record(call: call, path: path))
            return Result {
                if let error = state.scriptedError(for: call, at: path) { throw error }
                return try work(&state, path)
            }
        }
        return try result.get()
    }

    fileprivate static func parent(of path: String) -> String {
        let parent = path[..<(path.lastIndex(of: "/") ?? path.startIndex)]
        return parent.isEmpty ? "/" : String(parent)
    }
}

private extension FakeFileStore.State {
    static let kinds: [String: FileKind] = [
        "pdf": .pdf, "jpg": .jpeg, "jpeg": .jpeg, "png": .png, "heic": .heic, "tif": .tiff, "tiff": .tiff,
    ]

    mutating func add(_ path: String, content: Data?, modified: Date) {
        lastFileID += 1
        items[path] = FakeFileStore.Item(fileID: lastFileID, content: content, modified: modified)
    }

    /// The item itself and everything in it.
    func paths(from path: String) -> [String] { items.keys.filter { $0 == path || $0.hasPrefix(path + "/") } }

    /// The system cannot look into a folder that is only in iCloud.
    func requireLocalFolders(above path: String) throws {
        var folder = FakeFileStore.parent(of: path)
        while folder != "/" {
            if items[folder]?.isLocal == false { throw FileStoreError.notLocal }
            folder = FakeFileStore.parent(of: folder)
        }
    }

    func requireFree(_ path: String) throws {
        try requireLocalFolders(above: path)
        guard items[path] == nil else { throw FileStoreError.nameTaken }
        let parent = FakeFileStore.parent(of: path)
        guard parent == "/" || items[parent].map({ $0.content == nil }) == true else { throw FileStoreError.notFound }
        if items[parent]?.isLocal == false { throw FileStoreError.notLocal }
    }

    func names(in path: String) throws -> [String] {
        try requireLocalFolders(above: path)
        guard let folder = items[path] else { throw FileStoreError.notFound }
        guard folder.content == nil else { throw FileStoreError.other(ENOTDIR) }
        guard folder.isLocal else { throw FileStoreError.notLocal }
        return items.keys.filter { FakeFileStore.parent(of: $0) == path }.map { String($0.dropFirst(path.count + 1)) }
    }

    func entry(at url: URL) throws -> FileEntry? {
        let path = FakeFileStore.path(of: url)
        try requireLocalFolders(above: path)
        guard let item = items[path] else { return nil }
        let name = url.lastPathComponent
        return FileEntry(
            url: url, fileID: item.fileID, size: Int64(item.content?.count ?? 0), modified: item.modified,
            kind: item.content == nil ? nil : Self.kinds[(name as NSString).pathExtension.lowercased()],
            isDirectory: item.content == nil, isHidden: item.isHidden || name.hasPrefix("."),
            isLocal: item.isLocal, hasConflict: item.hasConflict)
    }

    /// The error of a call as a whole.
    mutating func scriptedError(for call: FakeFileStore.Call, at path: String) -> FileStoreError? {
        if let failing = failingNumber {
            failingNumber = failing.number > 1 ? (failing.number - 1, failing.error) : nil
            if failing.number == 1 { return failing.error }
        }
        return failure(of: call, at: path)
    }

    mutating func failure(of call: FakeFileStore.Call, at path: String) -> FileStoreError? {
        let index = failures.firstIndex { $0.call == call && $0.timesLeft > 0 && ($0.path == nil || $0.path == path) }
        guard let index else { return nil }
        failures[index].timesLeft -= 1
        return failures[index].error
    }
}
