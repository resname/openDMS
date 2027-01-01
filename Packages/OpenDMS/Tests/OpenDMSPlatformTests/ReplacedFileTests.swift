import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// After the move and a crash, another app saved the document into a new file.
private struct Replaced {
    let library = try! TestLibrary()
    let id: DocumentID
    let entry: JournalEntry
    /// As the index knew it before the crash.
    let original: Document
    let file: FileEntry

    init(_ kind: JournalEntry.Kind = .filing, to target: Location? = nil) async throws {
        let source = kind == .filing ? Location.inbox(name: "Scan 1.pdf") : .folder(library.b.id, path: "x.pdf")
        id = try await library.addDocument(at: source, state: kind == .filing ? .review : .filed)
        original = try #require(try library.store.document(id))
        let target = target ?? .folder(library.a.id, path: "Name.pdf")
        entry = try library.plan(id, to: target, kind: kind)
        let folders = try library.store.folders()
        let old = try #require(library.roots.url(for: source, folders: folders))
        let new = try #require(library.roots.url(for: target, folders: folders))
        try await library.files.moveExclusively(from: old, to: new)
        try Data("saved by another app".utf8).write(to: new, options: .atomic)
        file = try #require(try library.files.entry(at: new))
        #expect(file.fileID != original.fileID)
    }
}

@Test(arguments: [JournalEntry.Kind.filing, .correction], [false, true])
func offersAReplacedFileForReview(kind: JournalEntry.Kind, isPlaceholder: Bool) async throws {
    let scene = try await Replaced(kind), library = scene.library, services = library.services()
    let before = library.checksums(), paths = library.paths()
    if isPlaceholder { try library.files.makePlaceholder(scene.file.url) }
    #expect(try await services.recovery.run() == [.fileReplaced(scene.entry.id)])
    #expect(try library.state(of: scene.entry) == .failed)
    var expected = scene.original
    expected.location = scene.entry.target
    expected.folderID = library.a.id
    expected.state = .review
    expected.reasons.append(.fileReplaced)
    // Nothing of the new file is taken over.
    #expect(try library.store.document(scene.id) == expected)
    #expect(library.files.state.withLock { $0.downloads } == (isPlaceholder ? [scene.file.url] : []))
    #expect(library.paths() == paths)
    #expect(try await services.recovery.run() == [])

    // The user looks at it and confirms.
    func confirm() async throws -> Document {
        try await services.filer.move(scene.id, to: library.b.id, subfolder: nil, name: "y.pdf", kind: .filing, trigger: .user)
    }
    if isPlaceholder {
        await #expect(throws: FilingError.store(.notLocal)) { try await confirm() }
        library.files.state.withLock { $0.placeholders = [] }
    }
    let filed = try await confirm()
    #expect(filed.state == .filed && filed.reasons.isEmpty && filed.fileID == scene.file.fileID)
    try library.expectConsistentIndex(library.store, [scene.id])
    // The way back leads to the place where the user confirmed it.
    let undo = try await services.undo.undo(try #require(try services.undo.undoableEntry(for: scene.id)).id)
    #expect(undo.location == scene.entry.target)
    #expect(library.checksums() == before)
}

/// The document was filed to `B`. Then a correction to `A` was interrupted, and its file is gone. Another
/// one is at the target.
private func libraryWithAReplacedFile() async throws -> (TestLibrary, DocumentID) {
    let library = try TestLibrary(), services = library.services(), id = try await library.addDocument()
    _ = try await services.filer.move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
    try FileManager.default.moveItem(at: library.url.appending(path: "B/x.pdf"), to: library.root.appending(path: "x.pdf"))
    try library.addFile("A/Name.pdf", "a stranger's file")
    #expect(try await services.recovery.run() == [.fileReplaced(entry.id)])
    return (library, id)
}

enum Unconfirmed: CaseIterable, Sendable { case undo, automaticFiling, automaticCorrection }

/// Only the user can say that this file is the document.
@Test(arguments: Unconfirmed.allCases, [false, true])
func neverTakesOverAFileWithoutConfirmation(move: Unconfirmed, isPlaceholder: Bool) async throws {
    let (library, id) = try await libraryWithAReplacedFile(), services = library.services()
    let file = library.url.appending(path: "A/Name.pdf")
    if isPlaceholder { try library.files.makePlaceholder(file) }
    let before = library.checksums(), paths = library.paths(), document = try library.store.document(id)
    let journal = try library.store.journal(for: id), entry = try #require(try services.undo.undoableEntry(for: id))
    await #expect(throws: FilingError.fileNotConfirmed) {
        switch move {
        case .undo: try await services.undo.undo(entry.id)
        case .automaticFiling, .automaticCorrection:
            try await services.filer.move(
                id, to: library.b.id, subfolder: nil, name: "y.pdf",
                kind: move == .automaticFiling ? .filing : .correction, trigger: .automatic)
        }
    }
    #expect(try library.store.document(id) == document && library.store.journal(for: id) == journal)
    #expect(library.paths() == paths && library.checksums() == before)
}

/// Afterwards, every move can be undone as usual, back to the inbox.
@Test(arguments: [JournalEntry.Kind.filing, .correction])
func undoesEveryMoveAfterTheConfirmation(kind: JournalEntry.Kind) async throws {
    let (library, id) = try await libraryWithAReplacedFile(), services = library.services(), before = library.checksums()
    let file = try #require(try library.files.entry(at: library.url.appending(path: "A/Name.pdf")))
    let confirmed = try await services.filer
        .move(id, to: library.b.id, subfolder: nil, name: "y.pdf", kind: kind, trigger: .user)
    #expect(confirmed.state == .filed && confirmed.reasons.isEmpty && confirmed.fileID == file.fileID)
    try library.expectConsistentIndex(library.store, [id])
    for place in [Location.folder(library.a.id, path: "Name.pdf"), .inbox(name: "Scan 1.pdf")] {
        let entry = try #require(try services.undo.undoableEntry(for: id))
        #expect(try await services.undo.undo(entry.id).location == place)
        try library.expectConsistentIndex(library.store, [id])
    }
    #expect(library.checksums() == before)
}

enum Seen: CaseIterable, Sendable { case unchanged, sameContent, another }

/// The app ended after the user had confirmed the file. What is moved then has to be that file.
@Test(arguments: Seen.allCases) func repeatsOnlyWhatTheUserConfirmed(now: Seen) async throws {
    let (library, id) = try await libraryWithAReplacedFile(), file = library.url.appending(path: "A/Name.pdf")
    let seen = try #require(try library.files.entry(at: file)), document = try #require(try library.store.document(id))
    let entry = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .filing, trigger: .user, documentID: id, folderID: nil,
        source: document.location, target: .folder(library.b.id, path: "y.pdf"), fileID: seen.fileID, size: seen.size,
        sha256: try await library.files.sha256(of: file), undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
    if now != .unchanged {
        try FileManager.default.moveItem(at: file, to: library.root.appending(path: "seen.pdf"))
        try library.addFile("A/Name.pdf", now == .sameContent ? "a stranger's file" : "never seen")
    }
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [now == .another ? .leftInPlace(entry.id) : .repeated(entry.id)])
    #expect(library.paths() == [now == .another ? "A/Name.pdf" : "B/y.pdf"] && library.checksums() == before)
    #expect(try library.store.plannedEntries().isEmpty)
    if now == .another {
        var expected = document
        expected.reasons.append(.moveFailed)
        #expect(try library.store.document(id) == expected && expected.reasons.contains(.fileReplaced))
    } else {
        try library.expectConsistentIndex(library.store, [id])
    }
}

/// The original has its own ID, so nobody has to confirm anything. The other file stays where it is.
@Test func undoesTheOlderMoveIfTheOriginalIsBack() async throws {
    let (library, id) = try await libraryWithAReplacedFile(), services = library.services()
    try FileManager.default.moveItem(at: library.root.appending(path: "x.pdf"), to: library.url.appending(path: "B/back.pdf"))
    let before = library.checksums(), original = try #require(try library.store.document(id)).fileID
    let back = try await services.undo.undo(try #require(try services.undo.undoableEntry(for: id)).id)
    #expect(back.location == .inbox(name: "Scan 1.pdf") && back.fileID == original && back.reasons == [.returnedByUndo])
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The original is back where the other file was. Then an undo is allowed.
@Test func movesTheOriginalWithoutConfirmation() async throws {
    let (library, id) = try await libraryWithAReplacedFile()
    try library.moveByHand("A/Name.pdf", to: "A/other.pdf")
    try FileManager.default.moveItem(at: library.root.appending(path: "x.pdf"), to: library.url.appending(path: "A/Name.pdf"))
    let undo = library.services().undo, entry = try #require(try undo.undoableEntry(for: id))
    _ = try await undo.undo(entry.id)
    #expect(try library.store.document(id)?.reasons == [.returnedByUndo] && library.paths() == ["A/other.pdf", "_Inbox/Scan 1.pdf"])
    try library.expectConsistentIndex(library.store, [id])
}

/// A file with the same content is found, but it has another ID as well.
@Test(arguments: [false, true]) func neverFollowsAReplacedDocumentByItsContent(isInInbox: Bool) async throws {
    let library = try TestLibrary(), services = library.services(), id = try await library.addDocument(content: "same")
    if isInInbox {
        // The undo was interrupted, and the file is gone. Another scan has its name.
        _ = try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
        _ = try library.plan(id, to: .inbox(name: "Scan 1.pdf"), kind: .undo)
        try FileManager.default.removeItem(at: library.url.appending(path: "B/x.pdf"))
        try library.addFile("_Inbox/Scan 1.pdf", "a new scan")
    } else {
        _ = try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
        _ = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
        try FileManager.default.removeItem(at: library.url.appending(path: "B/x.pdf"))
        try library.addFile("A/Name.pdf", "a stranger's file")
    }
    #expect(try await services.recovery.run().count == 1)
    if !isInInbox { try library.moveByHand("A/Name.pdf", to: "A/other.pdf") }
    try library.addFile("B/copy.pdf", "same")
    let document = try library.store.document(id), before = library.checksums(), paths = library.paths()
    #expect(document?.reasons.contains(.fileReplaced) == true)
    let entry = try #require(try services.undo.undoableEntry(for: id))
    await #expect(throws: FilingError.fileNotConfirmed) { try await services.undo.undo(entry.id) }
    #expect(try library.store.document(id) == document)
    #expect(library.paths() == paths && library.checksums() == before)
}

/// The original was only out of reach. As soon as it is back, it counts, and not the file at the
/// indexed place.
@Test func prefersTheOriginalToTheReplacedFile() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(), original = library.root.appending(path: "original.pdf")
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    try FileManager.default.moveItem(at: library.inbox.appending(path: "Scan 1.pdf"), to: original)
    try library.addFile("A/Name.pdf")
    #expect(try await services.recovery.run() == [.fileReplaced(entry.id)])
    try FileManager.default.moveItem(at: original, to: library.url.appending(path: "B/back.pdf"))
    let before = library.checksums(), paths = library.paths()
    await #expect(throws: FilingError.sourceMissing) {
        try await services.filer.move(id, to: library.b.id, subfolder: nil, name: "y.pdf", kind: .filing, trigger: .user)
    }
    #expect(library.paths() == paths && library.checksums() == before)
}

/// In the inbox, only the content that was read is accepted, so the file is read again first.
@Test func readsAReplacedFileInTheInboxAgain() async throws {
    let scene = try await Replaced(.undo, to: .inbox(name: "Scan 1.pdf")), library = scene.library
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.fileReplaced(scene.entry.id)])
    let document = try #require(try library.store.document(scene.id))
    #expect(document.state == .review && document.reasons.contains(.fileReplaced))
    #expect(document.location == scene.entry.target && document.sha256 == scene.original.sha256 && document.folderID == nil)
    await #expect(throws: FilingError.contentChanged) {
        try await library.services().filer
            .move(scene.id, to: library.a.id, subfolder: nil, name: "y.pdf", kind: .filing, trigger: .user)
    }
    #expect(library.checksums() == before)
}

/// Its content cannot be compared, but nothing is taken over anyway.
@Test func offersAReplacedFileThatCannotBeRead() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "12345"), entry = try library.plan(id, to: .folder(library.a.id, path: "x.pdf"))
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.addFile("A/x.pdf", "54321")
    try await library.withoutAccess(to: "A/x.pdf") { () async throws in
        #expect(try await library.services().recovery.run() == [.fileReplaced(entry.id)])
    }
}

/// With something at both places, nobody can say more than that.
@Test func reportsBothIfTheTargetCannotBeRead() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "12345"), entry = try library.plan(id, to: .folder(library.a.id, path: "x.pdf"))
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.addFile("_Inbox/Scan 1.pdf", "a new scan")
    try library.addFile("A/x.pdf", "54321")
    try await library.withoutAccess(to: "A/x.pdf") { () async throws in
        #expect(try await library.services().recovery.run() == [.bothFound(entry.id)])
    }
}

enum Stranger: CaseIterable, Sendable {
    case somethingAtTheSource, originalElsewhere, anotherDocument, unsupportedFile, folder, link, unreadableFolder
}

/// Whose file it is, or whether it is one at all, is clear or cannot be known.
@Test(arguments: Stranger.allCases) func offersNoOtherItemForReview(stranger: Stranger) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), scan = library.inbox.appending(path: "Scan 1.pdf")
    let name = stranger == .unsupportedFile ? "Name.pages" : "Name.pdf"
    let target = Location.folder(library.a.id, path: name), entry = try library.plan(id, to: target)
    if stranger == .originalElsewhere {
        try library.moveByHand("_Inbox/Scan 1.pdf", to: "B/elsewhere.pdf")
    } else {
        try FileManager.default.removeItem(at: scan)
    }
    switch stranger {
    case .anotherDocument: _ = try await library.addDocument(at: target, state: .filed)
    case .folder: try library.addFolder("A/Name.pdf")
    case .link:
        try FileManager.default.createSymbolicLink(
            at: library.url.appending(path: "A/Name.pdf"), withDestinationURL: library.addFile("B/x.pdf"))
    default: try library.addFile("A/\(name)")
    }
    if stranger == .somethingAtTheSource { try library.addFile("_Inbox/Scan 1.pdf", "new scan") }
    if stranger == .unreadableFolder { library.files.state.withLock { _ = $0.unreadable.insert("B") } }
    let before = library.checksums(), paths = library.paths()
    guard case .neitherFound(entry.id, _, _) = try #require(try await library.services().recovery.run().first)
    else { Issue.record(); return }
    #expect(try library.store.document(id)?.state == .missing && library.store.document(id)?.location == entry.source)
    #expect(try library.state(of: entry) == .failed)
    #expect(library.paths() == paths && library.checksums() == before)
}

/// The finished move below has to be checked too, and the replaced file is not a lost move.
@Test func offersAReplacedFileAfterARestart() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer
        .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
    try library.moveByHand("B/x.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: true)
    let store = try library.restartedStore()
    #expect(try await library.services(store: store).recovery.run() == [.fileReplaced(entry.id)])
    #expect(try library.store.document(id)?.location == entry.target)
    #expect(try store.entriesToCheck().isEmpty)
}
