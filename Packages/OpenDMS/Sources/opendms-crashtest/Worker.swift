import Foundation
import OpenDMSCore
import OpenDMSPlatform
import Synchronization

/// Moves documents at random until it is killed. Runs in a process of its own.
///
/// It says on standard output what it does, one line for each step and before the step, so
/// that the parent knows what a kill interrupted. After recovery, and after every round of
/// undos, it waits until the parent has checked everything.
struct Worker {
    private let folder: TestFolder
    private let limit: Int
    private let undoesAll: Bool
    private let running: Running
    private var random: SeededGenerator
    private let store: SQLiteStore
    private let filer: Filer
    private let undo: UndoService
    private let recovery: Recovery

    /// - Parameters:
    ///   - limit: The number of operations.
    ///   - stop: Waits at this fault point for the kill, after passing it `skip` times. With a
    ///     kind, only operations of this kind count.
    ///   - undoesAll: Finally returns every document to the inbox.
    init(
        folder: TestFolder, seed: UInt64, limit: Int, stop: (point: FaultPoint, kind: OperationKind?, skip: Int)?,
        undoesAll: Bool
    ) throws {
        self.folder = folder
        self.limit = limit
        self.undoesAll = undoesAll
        random = SeededGenerator(seed: seed)

        let passesLeft = Mutex(stop?.skip ?? 0), running = Running()
        self.running = running
        let files = CoordinatedFileStore(), roots = Roots(library: folder.library, inbox: folder.inbox)
        store = try SQLiteStore(url: folder.database)
        filer = Filer(files: files, store: store, roots: roots, clock: { Date() }) { point in
            guard let stop, point == stop.point, stop.kind == nil || stop.kind == running.kind.withLock({ $0 })
            else { return Message.send(.passed, "\(point)") }
            let isHere = passesLeft.withLock { left in
                defer { left -= 1 }
                return left == 0
            }
            Message.send(isHere ? .stopped : .passed, "\(point)")
            if isHere { Self.waitForTheEnd() }
        }
        undo = UndoService(files: files, store: store, roots: roots, filer: filer)
        recovery = Recovery(files: files, store: store, roots: roots, filer: filer)
    }

    mutating func run() async {
        do {
            try await recover()
            for _ in 0..<limit { try await runOperation() }
            if undoesAll { try await undoAll() }
            Message.send(.finished)
        } catch {
            Message.send(.failed, "\(error)")
        }
        Self.waitForTheEnd()
    }

    private func recover() async throws {
        Message.send(.recovering)
        let outcomes = try await recovery.run()
        // Nobody else touches the files, so nothing can be at neither place.
        for case .neitherFound(_, let source, let target) in outcomes {
            throw Unexpected(what: "recovery found nothing at \(source) and \(target)")
        }
        Message.send(.recovered, outcomes.map(Self.text).joined(separator: " "))
        Self.waitForTheParent()
    }

    /// The outcome and what it is about, for the verifier.
    private static func text(_ outcome: RecoveryOutcome) -> String {
        switch outcome {
        case .completed(let id): "completed:\(id.rawValue)"
        case .repeated(let id): "repeated:\(id.rawValue)"
        case .reprocess(let id): "reprocess:\(id.rawValue)"
        case .leftInPlace(let id): "leftInPlace:\(id.rawValue)"
        case .bothFound(let id): "bothFound:\(id.rawValue)"
        case .neitherFound(let id, _, _): "neitherFound:\(id.rawValue)"
        case .fileReplaced(let id): "fileReplaced:\(id.rawValue)"
        case .foundAtOldPlace(let id): "foundAtOldPlace:\(id.rawValue)"
        case .folderPathTaken(let id, _): "folderPathTaken:\(id.rawValue)"
        }
    }

    // MARK: Waiting

    private static func waitForTheParent() {
        if readLine() == nil { exit(1) }
    }

    /// Ends the process only if the parent is gone or does not need it anymore.
    private static func waitForTheEnd() -> Never {
        while readLine() != nil {}
        exit(0)
    }

    // MARK: Random operations

    private struct Operation {
        let kind: OperationKind
        /// The document or the folder.
        let item: UUID
        var trigger = JournalEntry.Trigger.user
        let description: String
        /// The only error that is expected: a folder gets a name that a foreign item has.
        var nameIsTaken = false
        /// Also compares the result with what was asked for.
        let run: () async throws -> Void
    }

    private mutating func runOperation() async throws {
        let operation = try nextOperation()
        running.kind.withLock { $0 = operation.kind }
        let last = try store.journal(before: nil, limit: 1).first?.sequence ?? 0
        Message.send(.started, "\(operation.kind) \(operation.description)")
        do {
            try await operation.run()
            if operation.nameIsTaken { throw Unexpected(what: "a taken name was accepted") }
            try requireAttempt(of: operation, after: last, state: .done)
            Message.send(.ended)
        } catch FilingError.nameTaken where operation.nameIsTaken {
            try requireAttempt(of: operation, after: last, state: .failed)
            Message.send(.ended, "name taken, as expected")
        }
    }

    /// Whatever was returned: without its own entry in the journal, nothing was tried.
    private func requireAttempt(of operation: Operation, after last: Int64, state: JournalEntry.State) throws {
        let kind: JournalEntry.Kind = switch operation.kind {
        case .filing: .filing
        case .correction: .correction
        case .undo, .folderUndo: .undo
        case .folderRename: .folderRename
        }
        let entries = try store.journal(before: nil, limit: 2).filter { $0.sequence > last }
        guard entries.count == 1, let entry = entries.first, entry.kind == kind, entry.trigger == operation.trigger,
              (entry.documentID?.rawValue ?? entry.folderID?.rawValue) == operation.item, entry.state == state
        else { throw Unexpected(what: "\(operation.kind) has no matching entry in the journal, but \(entries)") }
    }

    /// The place that was asked for, in the answer and in the index.
    private func require(_ document: Document, at place: Location) throws {
        guard isPlace(document.location, place)
        else { throw Unexpected(what: "a document went to \(document.location) instead of \(place)") }
        guard try store.document(document.id)?.location == document.location
        else { throw Unexpected(what: "the index does not know that a document is at \(document.location)") }
    }

    private func require(_ folder: Folder, _ id: FolderID, at path: String) throws {
        guard folder.id == id, folder.path == path, try store.folders().first(where: { $0.id == id })?.path == path
        else { throw Unexpected(what: "a folder is called \(folder.path) instead of \(path)") }
    }

    /// Half of the draws are filings, a fifth each corrections and undos, a tenth folder
    /// renames. One fifth of the undos is for folder renames. A draw without a candidate, for
    /// example a filing while the inbox is empty, is no operation and is drawn again.
    private mutating func nextOperation() throws -> Operation {
        while true {
            let operation = switch Int.random(in: 0..<100, using: &random) {
            case ..<50: try filing()
            case ..<70: try correction()
            case ..<86: try documentUndo()
            case ..<90: try folderUndo()
            default: try folderRename()
            }
            if let operation { return operation }
        }
    }

    private mutating func filing() throws -> Operation? {
        let waiting = try store.documents(in: [.pending, .review]).filter { $0.location.isInInbox }
        guard let document = waiting.randomElement(using: &random) else { return nil }
        let (folder, subfolder, name) = try randomTarget()
        let trigger = document.state == .pending ? JournalEntry.Trigger.automatic : .user
        return Operation(
            kind: .filing, item: document.id.rawValue, trigger: trigger,
            description: "\(trigger) \(document.location) to \(folder.path)/\(subfolder ?? ""): \(name)"
        ) { [self] in
            let moved = try await filer.move(
                document.id, to: folder.id, subfolder: subfolder, name: name, kind: .filing, trigger: trigger)
            try require(moved, at: Self.location(folder, subfolder, name))
        }
    }

    private mutating func correction() throws -> Operation? {
        guard let document = try filedDocuments().randomElement(using: &random),
              case .folder(let id, let path) = document.location
        else { return nil }
        var (folder, subfolder, name) = try randomTarget()
        if Int.random(in: 0..<10, using: &random) == 0, let current = try store.folders().first(where: { $0.id == id }) {
            // Only upper and lower case change, so old and new name are the same file.
            let names = path.split(separator: "/").map { String($0) }
            (folder, subfolder, name) = (current, names.count > 1 ? names[0] : nil, Self.otherCase(names.last!))
        }
        let target = (folder: folder, subfolder: subfolder, name: name)
        return Operation(
            kind: .correction, item: document.id.rawValue,
            description: "\(path) to \(folder.path)/\(subfolder ?? ""): \(name)"
        ) { [self] in
            let moved = try await filer.move(
                document.id, to: target.folder.id, subfolder: target.subfolder, name: target.name, kind: .correction,
                trigger: .user)
            try require(moved, at: Self.location(target.folder, target.subfolder, target.name))
        }
    }

    private mutating func documentUndo() throws -> Operation? {
        guard let document = try filedDocuments().randomElement(using: &random) else { return nil }
        return Operation(kind: .undo, item: document.id.rawValue, description: "\(document.location)") { [self] in
            try await undoNewestMove(of: document)
        }
    }

    private func undoNewestMove(of document: Document) async throws {
        guard let entry = try undo.undoableEntry(for: document.id)
        else { throw Unexpected(what: "nothing to undo for a document at \(document.location)") }
        try require(try await undo.undo(entry.id), at: entry.source)
    }

    private func filedDocuments() throws -> [Document] {
        try store.documents(in: Set(DocumentState.allCases)).filter { !$0.location.isInInbox }
    }

    /// A third of the names collide: half of them with a file in the folder, half of them with
    /// one that left it. An undo of that one finds its old name taken.
    private mutating func randomTarget() throws -> (folder: Folder, subfolder: String?, name: String) {
        let folder = try store.folders().randomElement(using: &random)!
        let subfolder = folder.subfolderPerYear ? TestFolder.years.randomElement(using: &random) : nil
        let directory = self.folder.library.appending(path: folder.path).appending(path: subfolder ?? "")
        let choice = Int.random(in: 0..<6, using: &random)
        let day = Int.random(in: 10...28, using: &random), number = Int.random(in: 1...99_999, using: &random)
        let present = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [])
            .filter { $0.hasSuffix(".pdf") && !$0.hasPrefix(".") }.sorted()
        let left = try choice != 1 ? [] : store.journal(before: nil, limit: .max).compactMap { entry -> String? in
            guard entry.state == .done, case .folder(folder.id, let path) = entry.source else { return nil }
            let (parent, name) = Self.split(path)
            return parent == (subfolder.map { $0 + "/" } ?? "") && !present.contains(name) ? name : nil
        }
        if let name = left.randomElement(using: &random) { return (folder, subfolder, name) }
        if choice < 2, let name = present.randomElement(using: &random) { return (folder, subfolder, Self.withoutSuffix(name)) }
        return (folder, subfolder, "2026-03-\(day) Müller & Co – Letter \(number).pdf")
    }

    private mutating func folderRename() throws -> Operation? {
        let folders = try store.folders(), folder = folders.randomElement(using: &random)!
        let (parent, current) = Self.split(folder.path)
        let choice = Int.random(in: 0..<15, using: &random)
        let foreign = (parent.isEmpty ? TestFolder.foreignNames : TestFolder.foreignNamesInside).randomElement(using: &random)!
        let free = TestFolder.folderNames.filter { Self.isFree(parent + $0, folders) }.randomElement(using: &random)!
        let isTaken = choice < 5
        let name = isTaken ? foreign : choice < 8 ? Self.otherCase(current) : free
        return Operation(
            kind: .folderRename, item: folder.id.rawValue, description: "\(folder.path) to \(name)", nameIsTaken: isTaken
        ) { [self] in
            try require(try await filer.renameFolder(folder.id, to: name), folder.id, at: parent + name)
        }
    }

    private mutating func folderUndo() throws -> Operation? {
        let folders = try store.folders(), folder = folders.randomElement(using: &random)!
        var undoable: [JournalEntry] = []
        for entry in try store.journal(before: nil, limit: .max).reversed()
        where entry.documentID == nil && entry.folderID == folder.id && entry.state == .done {
            if entry.undoes == nil { undoable.append(entry) } else { undoable.removeLast() }
        }
        guard let entry = undoable.last, case .library(let path) = entry.source else { return nil }
        let (parent, _) = Self.split(folder.path), (_, name) = Self.split(path)
        // Another folder can have the name by now. That is refused at once.
        guard Self.isFree(parent + name, folders.filter { $0.id != folder.id }) else { return nil }
        return Operation(
            kind: .folderUndo, item: folder.id.rawValue, description: "\(folder.path) to \(name)"
        ) { [self] in
            try require(try await undo.undoFolderRename(entry.id), folder.id, at: parent + name)
        }
    }

    // MARK: Undoing everything

    /// One step for every document, then the next one, so that the documents depend on
    /// each other as little as the design promises.
    private func undoAll() async throws {
        while case let documents = try filedDocuments(), !documents.isEmpty {
            for document in documents { try await undoNewestMove(of: document) }
            Message.send(.roundUndone, "\(documents.count)")
            Self.waitForTheParent()
        }
    }

    // MARK: Names

    private static func isFree(_ path: String, _ folders: [Folder]) -> Bool {
        !folders.contains { $0.path.lowercased() == path.lowercased() }
    }

    private static func split(_ path: String) -> (parent: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[...slash]), String(path[path.index(after: slash)...]))
    }

    private static func otherCase(_ name: String) -> String {
        name == name.lowercased() ? name.uppercased() : name.lowercased()
    }

    private static func withoutSuffix(_ path: String) -> String { path.replacing(/(\ \([0-9]+\))+(?=\.[A-Za-z]+$)/, with: "") }

    private static func location(_ folder: Folder, _ subfolder: String?, _ name: String) -> Location {
        .folder(folder.id, path: (subfolder.map { $0 + "/" } ?? "") + name)
    }

    private func isPlace(_ location: Location, _ wanted: Location) -> Bool {
        switch (location, wanted) {
        case (.inbox(let name), .inbox(let other)): Suffix.isSame(name, orNumbered: other)
        case (.folder(let folder, let path), .folder(let otherFolder, let other)):
            folder == otherFolder && Suffix.isSame(path, orNumbered: other)
        default: false
        }
    }
}

/// The operation that passes the fault points now. Nothing during recovery.
private final class Running: Sendable {
    let kind = Mutex<OperationKind?>(nil)
}

struct Unexpected: Error, CustomStringConvertible {
    let what: String
    var description: String { what }
}

enum OperationKind: String, CaseIterable { case filing, correction, undo, folderRename, folderUndo }

extension Location {
    var isInInbox: Bool {
        if case .inbox = self { true } else { false }
    }
}

/// One line from the worker to the parent.
struct Message {
    enum Name: String {
        case recovering, recovered, started, passed, stopped, ended, roundUndone, finished, failed
    }
    let name: Name
    let text: String
    var words: [String] { text.split(separator: " ").map(String.init) }

    init?(line: String) {
        let parts = line.split(separator: " ", maxSplits: 1)
        guard let name = parts.first.flatMap({ Name(rawValue: String($0)) }) else { return nil }
        self.name = name
        text = parts.count > 1 ? String(parts[1]) : ""
    }

    /// One call of the system without a buffer, so a kill cannot swallow what was said before.
    static func send(_ name: Name, _ text: String = "") {
        let line = Array("\(name.rawValue) \(text.replacing("\n", with: " "))\n".utf8)
        // Without the parent, nobody checks what happens.
        if write(STDOUT_FILENO, line, line.count) != line.count { exit(1) }
    }
}

/// SplitMix64. The same seed gives the same numbers.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
