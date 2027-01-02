import CryptoKit
import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// A library with an inbox, the folders `A` and `B` and a database, all of it temporary.
final class TestLibrary: Sendable {
    let root = URL.temporaryDirectory.appending(path: "TestLibrary-\(UUID().uuidString)", directoryHint: .isDirectory)
    let url, inbox: URL
    let a = Folder(id: FolderID(), path: "A", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    let b = Folder(id: FolderID(), path: "B", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    let files = TestFiles()
    let store: SQLiteStore
    private let opened: Mutex<[SQLiteStore]>
    private let seconds = Mutex(0)

    var roots: Roots { Roots(library: url, inbox: inbox) }
    var databaseURL: URL { root.appending(path: "database/openDMS.sqlite") }

    init(inboxInside: Bool = true) throws {
        url = root.appending(path: "library", directoryHint: .isDirectory)
        inbox = (inboxInside ? url : root).appending(path: "_Inbox", directoryHint: .isDirectory)
        for folder in [url.appending(path: "A"), url.appending(path: "B"), inbox, root.appending(path: "database")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let database = root.appending(path: "database/openDMS.sqlite")
        try Self.emptyDatabase.get().write(to: database)
        store = try Self.withoutFlushing(SQLiteStore(url: database))
        opened = Mutex([store])
        try store.save(a)
        try store.save(b)
    }

    deinit {
        // SQLite complains about files that disappear while they are open.
        for store in opened.withLock({ $0 }) { try? store.close() }
        try? FileManager.default.removeItem(at: root)
    }

    private static let emptyDatabase = Result {
        let folder = URL.temporaryDirectory.appending(path: "TestLibrary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "empty.sqlite")
        try SQLiteStore(url: file).close()
        return try Data(contentsOf: file)
    }

    /// Hundreds of tests start together, and each transaction waited for the disk. That blocked all threads
    /// of the pool, and tests that measure real time had their turn after a minute. No test can cut the power.
    private static func withoutFlushing(_ store: SQLiteStore) throws -> SQLiteStore {
        try store.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = OFF") }
        return store
    }

    /// A second connection to the same database, like after a restart.
    func reopenedStore() throws -> SQLiteStore {
        let store = try Self.withoutFlushing(SQLiteStore(url: databaseURL))
        opened.withLock { $0.append(store) }
        return store
    }

    /// The Mac was started again, so the moves that are `done` have to be checked.
    func restartedStore() throws -> SQLiteStore {
        let store = try Self.withoutFlushing(SQLiteStore(url: databaseURL, bootSession: UUID().uuidString))
        opened.withLock { $0.append(store) }
        return store
    }

    /// Every call is one second later.
    @Sendable func tick() -> Date {
        Date(timeIntervalSinceReferenceDate: seconds.withLock { $0 += 1; return Double($0) })
    }

    func services(
        files: (any FileStore)? = nil, store: (any Store)? = nil,
        fault: @escaping @Sendable (FaultPoint) -> Void = { _ in }
    ) -> Services {
        let files = files ?? self.files, store = store ?? self.store
        let filer = Filer(files: files, store: store, roots: roots, clock: { self.tick() }, fault: fault)
        return Services(
            filer: filer, undo: UndoService(files: files, store: store, roots: roots, filer: filer),
            recovery: Recovery(files: files, store: store, roots: roots, filer: filer))
    }

    // MARK: Files

    @discardableResult
    func addFile(_ path: String, _ content: String? = nil) throws -> URL {
        let file = url.appending(path: path)
        try Data((content ?? "content of \(path) \(UUID())").utf8).write(to: file, options: .withoutOverwriting)
        return file
    }

    func addFolder(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: false)
    }

    /// Like the user in Finder, without the app.
    func moveByHand(_ path: String, to target: String) throws {
        try FileManager.default.moveItem(at: url.appending(path: path), to: url.appending(path: target))
    }

    /// A file and its document, as if it had just been scanned or filed.
    func addDocument(
        at location: Location = .inbox(name: "Scan 1.pdf"), content: String? = nil, state: DocumentState = .review
    ) async throws -> DocumentID {
        let file = try #require(roots.url(for: location, folders: try store.folders()))
        try Data((content ?? "content \(UUID())").utf8).write(to: file, options: .withoutOverwriting)
        let entry = try #require(try files.entry(at: file))
        let id = DocumentID()
        try store.save(Document(
            id: id, state: state, location: location, originalName: file.lastPathComponent, fileID: entry.fileID,
            size: entry.size, sha256: try await files.sha256(of: file), modified: entry.modified,
            reasons: state == .review ? [.needsConfirmation] : [], metadata: nil, folderID: nil,
            receivedAt: Date(timeIntervalSinceReferenceDate: 0), filedAt: nil))
        return id
    }

    /// Paths of all files below the library, and of the inbox if it is somewhere else.
    func paths() -> Set<String> { Set(allFiles().map { $0.path }) }

    /// How often each content exists. Every test compares this before and after.
    func checksums() -> [String: Int] {
        Dictionary(allFiles().map { (Self.sha256($0.url), 1) }, uniquingKeysWith: +)
    }

    private func allFiles() -> [(path: String, url: URL)] {
        (inbox.path().hasPrefix(url.path()) ? [url] : [url, inbox]).flatMap { root in
            let names = FileManager.default.enumerator(atPath: root.path(percentEncoded: false))?
                .compactMap { $0 as? String } ?? []
            return names.map { ($0.precomposedStringWithCanonicalMapping, root.appending(path: $0)) }
                .filter { (try? $0.1.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
        }
    }

    private static func sha256(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "unreadable" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Like an app that saves: into the same file, or into a new one that takes its place.
    func edit(_ path: String, atomically: Bool) throws {
        let file = url.appending(path: path), id = try #require(try files.entry(at: file)).fileID
        try Data("edited \(UUID())".utf8).write(to: file, options: atomically ? .atomic : [])
        #expect(try (files.entry(at: file)?.fileID == id) != atomically)
    }

    /// Takes all rights of a file or folder away while `work` runs.
    func withoutAccess(to path: String, _ work: () async throws -> Void) async throws {
        let item = url.appending(path: path).path(percentEncoded: false)
        #expect(chmod(item, 0) == 0)
        defer { chmod(item, 0o700) }
        try await work()
    }

    // MARK: Journal

    /// What a crash leaves behind: a planned entry, while the file is wherever the test puts it.
    func plan(
        _ id: DocumentID, to target: Location, kind: JournalEntry.Kind = .filing, trigger: JournalEntry.Trigger = .user,
        undoes: JournalID? = nil
    ) throws -> JournalEntry {
        let document = try #require(try store.document(id))
        return try store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: kind, trigger: trigger, documentID: id, folderID: nil,
            source: document.location, target: target, fileID: document.fileID, size: document.size,
            sha256: document.sha256, undoes: undoes, state: .planned, createdAt: Date(), finishedAt: nil))
    }

    func state(of entry: JournalEntry) throws -> JournalEntry.State? {
        try store.journal(before: nil, limit: 99).first { $0.id == entry.id }?.state
    }

    // MARK: Checks

    /// Every document is where the index says, with its content, and nothing is left open.
    func expectConsistentIndex(
        _ store: any Store, _ documents: [DocumentID], folders active: [Folder]? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        #expect(try store.plannedEntries().isEmpty, sourceLocation: sourceLocation)
        let folders = try store.folders()
        for id in documents {
            let document = try #require(try store.document(id), sourceLocation: sourceLocation)
            let file = try #require(roots.url(for: document.location, folders: folders), sourceLocation: sourceLocation)
            #expect(Self.sha256(file) == document.sha256, sourceLocation: sourceLocation)
            #expect(try files.entry(at: file)?.fileID == document.fileID, sourceLocation: sourceLocation)
        }
        for folder in active ?? folders {
            #expect(try files.entry(at: url.appending(path: folder.path))?.isDirectory == true, sourceLocation: sourceLocation)
        }
    }
}

struct Services: Sendable {
    let filer: Filer
    let undo: UndoService
    let recovery: Recovery
}

/// The real file system, with failures and placeholders on request.
final class TestFiles: FileStore {
    struct State {
        var moveErrors: [FileStoreError] = []
        /// File IDs of files and folders whose content is only in iCloud.
        var placeholders: Set<UInt64> = []
        var downloads: [URL] = []
        /// Names of files and folders without access.
        var unreadable: Set<String> = []
        /// Names of files whose content another app keeps for now.
        var held: Set<String> = []
        /// What was put on the disk, and the error of every attempt.
        var flushes: [[URL]] = []
        var flushError: FileStoreError?
    }
    let state = Mutex(State())
    private let real = CoordinatedFileStore()
    /// Runs before every move, and after it. Replaced through `init`.
    private let beforeMove, afterMove: @Sendable (_ source: URL, _ target: URL) async throws -> Void
    private let beforeEntry, beforeList: @Sendable (URL) -> Void

    init(
        beforeMove: @escaping @Sendable (URL, URL) async throws -> Void = { _, _ in },
        afterMove: @escaping @Sendable (URL, URL) async throws -> Void = { _, _ in },
        beforeEntry: @escaping @Sendable (URL) -> Void = { _ in }, beforeList: @escaping @Sendable (URL) -> Void = { _ in }
    ) {
        self.beforeEntry = beforeEntry
        self.beforeList = beforeList
        self.beforeMove = beforeMove
        self.afterMove = afterMove
    }

    func failNextMoves(_ errors: FileStoreError...) { state.withLock { $0.moveErrors += errors } }
    func makePlaceholder(_ url: URL) throws {
        let id = try #require(try real.entry(at: url)).fileID
        state.withLock { _ = $0.placeholders.insert(id) }
    }

    private func adjusted(_ entry: FileEntry) -> FileEntry {
        guard state.withLock({ $0.placeholders.contains(entry.fileID) }) else { return entry }
        return FileEntry(
            url: entry.url, fileID: entry.fileID, size: entry.size, modified: entry.modified, kind: entry.kind,
            isDirectory: entry.isDirectory, isHidden: entry.isHidden, isLocal: false, hasConflict: entry.hasConflict)
    }

    /// The system cannot look into a folder that is only in iCloud.
    private func requireContent(of folder: URL) throws {
        let placeholders = state.withLock { $0.placeholders }
        guard !placeholders.isEmpty else { return }
        var folder = folder
        while folder.pathComponents.count > 1 {
            if let entry = try real.entry(at: folder), placeholders.contains(entry.fileID) { throw FileStoreError.notLocal }
            folder.deleteLastPathComponent()
        }
    }

    func list(_ directory: URL) throws -> [FileEntry] {
        beforeList(directory)
        try requireContent(of: directory)
        if state.withLock({ $0.unreadable.contains(directory.lastPathComponent) }) { throw FileStoreError.accessLost }
        return try real.list(directory).map(adjusted)
    }
    func names(in directory: URL) throws -> [String] {
        try requireContent(of: directory)
        if state.withLock({ $0.unreadable.contains(directory.lastPathComponent) }) { throw FileStoreError.accessLost }
        return try real.names(in: directory)
    }
    func entry(at url: URL) throws -> FileEntry? {
        beforeEntry(url)
        try requireContent(of: url.deletingLastPathComponent())
        if state.withLock({ $0.unreadable.contains(url.lastPathComponent) }) { throw FileStoreError.accessLost }
        return try real.entry(at: url).map(adjusted)
    }
    func requestDownload(_ url: URL) throws { state.withLock { $0.downloads.append(url) } }
    func sha256(of url: URL) async throws -> String {
        if let entry = try entry(at: url), !entry.isLocal { throw FileStoreError.notLocal }
        if state.withLock({ $0.held.contains(url.lastPathComponent) }) { throw FileStoreError.notLocal }
        return try await real.sha256(of: url)
    }
    func moveExclusively(from: URL, to: URL) async throws {
        try await beforeMove(from, to)
        if let error = state.withLock({ $0.moveErrors.isEmpty ? nil : $0.moveErrors.removeFirst() }) { throw error }
        try await real.moveExclusively(from: from, to: to)
        try await afterMove(from, to)
    }
    func createDirectory(_ url: URL) throws { try real.createDirectory(url) }
    func sameVolume(_ a: URL, _ b: URL) throws -> Bool { try real.sameVolume(a, b) }
    func flush(_ items: [URL]) async throws {
        let error = state.withLock { $0.flushes.append(items); return $0.flushError }
        if let error { throw error }
        try await real.flush(items)
    }
}

/// Ends a process at any call. After the cut, nothing it tries has an effect.
final class Power: Sendable {
    struct Cut: Error {}
    private let state: Mutex<(callsLeft: Int, isOn: Bool, calls: [String])>
    private let failure = Mutex<(any Error & Sendable)?>(nil)
    var isOn: Bool { state.withLock { $0.isOn } }
    /// The names of all calls that had an effect.
    var calls: [String] { state.withLock { $0.calls } }

    init(calls: Int = .max) { state = Mutex((calls, true, [])) }
    func cut() { state.withLock { $0.isOn = false } }
    private let singleFailure = Mutex<(callsLeft: Int, error: any Error & Sendable)?>(nil)
    /// Whether the call of `failOnce` was reached.
    var hasFailedOnce: Bool { singleFailure.withLock { ($0?.callsLeft ?? 0) < 0 } }
    /// Only this call throws, counted from 1. All others work.
    func failOnce(at call: Int, with error: any Error & Sendable) { singleFailure.withLock { $0 = (call - 1, error) } }
    /// Every call throws this until it is set to `nil`.
    func fail(with error: (any Error & Sendable)?) { failure.withLock { $0 = error } }
    func use(_ call: String = #function) throws {
        if let failure = failure.withLock({ $0 }) { throw failure }
        try singleFailure.withLock { failure in
            guard let (callsLeft, error) = failure, callsLeft >= 0 else { return }
            failure?.callsLeft -= 1
            if callsLeft == 0 { throw error }
        }
        try state.withLock {
            if $0.callsLeft == 0 { $0.isOn = false }
            guard $0.isOn else { throw Cut() }
            $0.callsLeft -= 1
            $0.calls.append(call)
        }
    }
}

struct PoweredFiles: FileStore {
    let base: any FileStore
    let power: Power
    func list(_ directory: URL) throws -> [FileEntry] { try power.use(); return try base.list(directory) }
    func names(in directory: URL) throws -> [String] { try power.use(); return try base.names(in: directory) }
    func entry(at url: URL) throws -> FileEntry? { try power.use(); return try base.entry(at: url) }
    func requestDownload(_ url: URL) throws { try power.use(); try base.requestDownload(url) }
    func sha256(of url: URL) async throws -> String { try power.use(); return try await base.sha256(of: url) }
    func moveExclusively(from: URL, to: URL) async throws { try power.use(); try await base.moveExclusively(from: from, to: to) }
    func createDirectory(_ url: URL) throws { try power.use(); try base.createDirectory(url) }
    func sameVolume(_ a: URL, _ b: URL) throws -> Bool { try power.use(); return try base.sameVolume(a, b) }
    func flush(_ items: [URL]) async throws { try power.use(); try await base.flush(items) }
}

struct PoweredStore: Store {
    let base: any Store
    let power: Power
    /// Fails `finish` with this state, as if the disk were full.
    var refusedState: JournalEntry.State?
    var refusal: any Error & Sendable = Power.Cut()
    func folders() throws -> [Folder] { try power.use(); return try base.folders() }
    func save(_ folder: Folder) throws { try power.use(); try base.save(folder) }
    func document(_ id: DocumentID) throws -> Document? { try power.use(); return try base.document(id) }
    func save(_ document: Document) throws { try power.use(); try base.save(document) }
    func saveWithoutText(_ document: Document) throws { try power.use(); try base.saveWithoutText(document) }
    func document(fileID: UInt64) throws -> Document? { try power.use(); return try base.document(fileID: fileID) }
    func documents(sha256: String) throws -> [Document] { try power.use(); return try base.documents(sha256: sha256) }
    func documents(in states: Set<DocumentState>) throws -> [Document] { try power.use(); return try base.documents(in: states) }
    func append(_ entry: JournalEntry) throws -> JournalEntry { try power.use(); return try base.append(entry) }
    func retarget(_ id: JournalID, to target: Location) throws { try power.use(); try base.retarget(id, to: target) }
    func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws {
        try power.use("finish \(state)")
        if state == refusedState { throw refusal }
        try base.finish(id, state: state, document: document, folder: folder)
    }
    func entriesToCheck() throws -> [JournalEntry] { try power.use(); return try base.entriesToCheck() }
    func finishCheck(of entries: [JournalID], notMoved: [JournalID], document: Document?, folders: [Folder]) throws {
        try power.use()
        if notMoved.isEmpty == false, refusedState == .notMoved { throw refusal }
        try base.finishCheck(of: entries, notMoved: notMoved, document: document, folders: folders)
    }
    func plannedEntries() throws -> [JournalEntry] { try power.use(); return try base.plannedEntries() }
    func journal(for document: DocumentID) throws -> [JournalEntry] { try power.use(); return try base.journal(for: document) }
    func journal(before sequence: Int64?, limit: Int) throws -> [JournalEntry] {
        try power.use()
        return try base.journal(before: sequence, limit: limit)
    }
    func saveText(_ pages: [PageText], for id: DocumentID) throws { try power.use(); try base.saveText(pages, for: id) }
    func text(of id: DocumentID) throws -> [PageText] { try power.use(); return try base.text(of: id) }
    func documentsWithoutText(after last: DocumentID?, limit: Int) throws -> [Document] {
        try power.use()
        return try base.documentsWithoutText(after: last, limit: limit)
    }
    func search(_ query: String, limit: Int) async throws -> [SearchHit] {
        try power.use()
        return try await base.search(query, limit: limit)
    }
    func save(_ suggestion: StoredSuggestion) throws { try power.use(); try base.save(suggestion) }
    func latestSuggestion(for id: DocumentID) throws -> StoredSuggestion? {
        try power.use()
        return try base.latestSuggestion(for: id)
    }
    func save(_ decision: Decision) throws { try power.use(); try base.save(decision) }
    func decisions() throws -> [Decision] { try power.use(); return try base.decisions() }
    func latestDecision(for id: DocumentID) throws -> Decision? { try power.use(); return try base.latestDecision(for: id) }
    func confirmedFilings() throws -> [ConfirmedFiling] { try power.use(); return try base.confirmedFilings() }
    func similarFiled(to text: String, limit: Int) throws -> [DocumentID] {
        try power.use()
        return try base.similarFiled(to: text, limit: limit)
    }
    func countAttempt(for id: DocumentID) throws -> Int { try power.use(); return try base.countAttempt(for: id) }
    func attempts(for id: DocumentID) throws -> Int { try power.use(); return try base.attempts(for: id) }
    func setAttempts(_ count: Int, for id: DocumentID) throws { try power.use(); try base.setAttempts(count, for: id) }
    func countOpening(of file: FileEntry) throws -> Int { try power.use(); return try base.countOpening(of: file) }
    func openings(of file: FileEntry) throws -> Int { try power.use(); return try base.openings(of: file) }
    func forgetOpenings(of file: FileEntry) throws { try power.use(); try base.forgetOpenings(of: file) }
    func noteMoves(_ entries: [JournalID]) throws { try power.use(); try base.noteMoves(entries) }
    func notedMoves() throws -> [JournalEntry] { try power.use(); return try base.notedMoves() }
    func forgetMoves(_ entries: [JournalID]) throws { try power.use(); try base.forgetMoves(entries) }
    func waitingFiles() throws -> [WaitingFile] { try power.use(); return try base.waitingFiles() }
    func save(_ waitingFiles: [WaitingFile]) throws { try power.use(); try base.save(waitingFiles) }
    func replacement() throws -> DatabaseReplacement? { try power.use(); return try base.replacement() }
    func finishRebuild() throws { try power.use(); try base.finishRebuild() }
    func confirmReplacement() throws { try power.use(); try base.confirmReplacement() }
}
