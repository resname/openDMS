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

/// The older move can still be undone, because the file at the indexed place counts if the
/// original exists nowhere.
@Test func undoesAnOlderMoveOfAReplacedFile() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument()
    _ = try await services.filer.move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
    try library.moveByHand("B/x.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: true)
    let before = library.checksums(), folders = try library.store.folders()
    #expect(try await services.recovery.run() == [.fileReplaced(entry.id)])
    let finder = FileFinder(files: library.files, store: library.store, roots: library.roots)
    let document = try #require(try library.store.document(id))
    #expect(try finder.file(of: document, folders)?.url == library.files.entry(at: library.url.appending(path: "A/Name.pdf"))?.url)
    let back = try await services.undo.undo(try #require(try services.undo.undoableEntry(for: id)).id)
    #expect(back.location == .inbox(name: "Scan 1.pdf") && back.reasons == [.returnedByUndo])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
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
