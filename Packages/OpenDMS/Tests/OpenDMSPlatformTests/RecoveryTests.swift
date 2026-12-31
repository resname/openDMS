import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// What a crash leaves behind: a planned entry, while the file is wherever the test puts it.
private func plan(
    _ library: TestLibrary, _ id: DocumentID, to target: Location, kind: JournalEntry.Kind = .filing,
    trigger: JournalEntry.Trigger = .user
) throws -> JournalEntry {
    let document = try #require(try library.store.document(id))
    return try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: kind, trigger: trigger, documentID: id, folderID: nil,
        source: document.location, target: target, fileID: document.fileID, size: document.size,
        sha256: document.sha256, undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
}

private func planRename(
    _ library: TestLibrary, _ folder: Folder, to name: String, kind: JournalEntry.Kind = .folderRename
) throws -> JournalEntry {
    let item = try #require(try library.files.entry(at: library.url.appending(path: folder.path)))
    return try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: nil, folderID: folder.id,
        source: .library(path: folder.path), target: .library(path: name), fileID: item.fileID, size: 0,
        sha256: nil, undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
}

private func state(of entry: JournalEntry, in library: TestLibrary) throws -> JournalEntry.State? {
    try library.store.journal(before: nil, limit: 99).first { $0.id == entry.id }?.state
}

// MARK: Only the original

@Test func repeatsAMoveOfTheUser() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let target = Location.folder(library.a.id, path: "2025/Name (2).pdf"), entry = try plan(library, id, to: target)
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    #expect(try library.store.journal(for: id).map(\.state) == [.done, .notMoved])
    #expect(try library.store.document(id)?.location == target)
    #expect(library.paths() == ["A/2025/Name (2).pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(try await library.services().recovery.run() == [])
    #expect(library.checksums() == before)
}

@Test func processesAnAutomaticFilingAgain() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), trigger: .automatic)
    #expect(try await library.services().recovery.run() == [.reprocess(id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    // Noted in the index too, in case nobody gets to read the outcome.
    #expect(try library.store.document(id)?.state == .pending)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test(arguments: [JournalEntry.Kind.correction, .undo])
func leavesCorrectionsAndUndosInPlace(kind: JournalEntry.Kind) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let before = library.checksums(), document = try library.store.document(id)
    let entry = try plan(library, id, to: .folder(library.b.id, path: "x.pdf"), kind: kind)
    #expect(try await library.services().recovery.run() == [.leftInPlace(entry.id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    #expect(try library.store.document(id) == document)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func startsOverIfTheOriginalChanged() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    try Data("changed".utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.reprocess(id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    #expect(try library.store.document(id)?.state == .pending)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    #expect(library.checksums() == before)
}

/// Such a document is never filed automatically, so it must not become `pending`.
@Test(arguments: [JournalEntry.Trigger.user, .automatic], [ReviewReason.returnedByUndo, .foundAtOldPlace, .fileReplaced])
func keepsAReturnedDocumentInReview(trigger: JournalEntry.Trigger, reason: ReviewReason) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    var document = try #require(try library.store.document(id))
    document.reasons = [reason]
    try library.store.save(document)
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), trigger: trigger)
    try Data("changed".utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.leftInPlace(entry.id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    #expect(try library.store.document(id) == document)
    #expect(library.checksums() == before)
}

@Test func asksAgainIfTheMoveCannotBeRepeated() async throws {
    let library = try TestLibrary()
    let first = try await library.addDocument(), second = try await library.addDocument(at: .inbox(name: "Scan 2.pdf"))
    let before = library.checksums()
    let intoA = try plan(library, first, to: .folder(library.a.id, path: "Name.pdf"))
    let intoB = try plan(library, second, to: .folder(library.b.id, path: "Name.pdf"))
    try library.moveByHand("A", to: "Elsewhere")
    library.files.failNextMoves(.noSpace)
    #expect(try await library.services().recovery.run() == [.leftInPlace(intoA.id), .leftInPlace(intoB.id)])
    for id in [first, second] {
        #expect(try library.store.document(id)?.state == .review)
        #expect(try library.store.document(id)?.reasons.contains(.moveFailed) == true)
    }
    #expect(try library.store.journal(for: second).map(\.state) == [.failed, .notMoved])
    #expect(try library.store.plannedEntries().isEmpty)
    #expect(library.checksums() == before)
}

/// The file is not on the Mac at the moment. The user's decision must not be lost.
@Test func keepsTheEntryUntilThePlaceholderIsDownloaded() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.files.makePlaceholder(library.inbox.appending(path: "Scan 1.pdf"))
    #expect(try await library.services().recovery.run() == [])
    #expect(try library.store.plannedEntries() == [entry])
    #expect(library.files.state.withLock { $0.downloads.count } == 1)
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Only the target

@Test(arguments: [false, true])
func completesAMoveThatHappened(targetIsAPlaceholder: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let target = Location.folder(library.a.id, path: "Name.pdf"), entry = try plan(library, id, to: target)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    if targetIsAPlaceholder { try library.files.makePlaceholder(library.url.appending(path: "A/Name.pdf")) }
    // A new scan took the old name. It is none of our business.
    try library.addFile("_Inbox/Scan 1.pdf", "new scan")
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    let document = try #require(try library.store.document(id))
    #expect(document.state == .filed && document.location == target && document.reasons.isEmpty)
    #expect(document.folderID == library.a.id && document.filedAt != nil)
    #expect(try state(of: entry, in: library) == .done)
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums().filter { before.keys.contains($0.key) } == before)
}

/// iCloud can give a file a new ID when it downloads it again.
@Test func recognizesTheContentAtTheTarget() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "same"), before = library.checksums()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.addFile("A/Name.pdf", "same")
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// A rename keeps the file ID, so this is the same document, whatever its content is now.
@Test(arguments: [JournalEntry.Kind.filing, .correction, .undo])
func completesAMoveOfAFileThatWasEditedAfterwards(kind: JournalEntry.Kind) async throws {
    let library = try TestLibrary()
    let source = kind == .filing ? Location.inbox(name: "Scan 1.pdf") : .folder(library.b.id, path: "x.pdf")
    let target = kind == .undo ? Location.inbox(name: "Scan 1.pdf") : .folder(library.a.id, path: "Name.pdf")
    let id = try await library.addDocument(at: source, state: kind == .filing ? .review : .filed)
    let entry = try plan(library, id, to: target, kind: kind)
    let path = kind == .undo ? "_Inbox/Scan 1.pdf" : "A/Name.pdf"
    try library.moveByHand(kind == .filing ? "_Inbox/Scan 1.pdf" : "B/x.pdf", to: path)
    try library.edit(path, atomically: false)
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    let document = try #require(try library.store.document(id))
    #expect(document.location == target && document.state == (kind == .undo ? .review : .filed))
    #expect(document.sha256 != entry.sha256 && document.size != entry.size)
    // The journal still says what was moved.
    #expect(try library.store.journal(for: id).first?.sha256 == entry.sha256)
    try library.expectConsistentIndex(library.store, [id])
    _ = try await library.services().filer
        .move(id, to: library.b.id, subfolder: nil, name: "Next.pdf", kind: .correction, trigger: .user)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The process can have ended between the move and the flush.
@Test(arguments: [nil, FileStoreError.other(EIO)])
func flushesAMoveThatHappened(error: FileStoreError?) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    library.files.state.withLock { $0.flushError = error }
    func run() async throws -> ([RecoveryOutcome], [String]) {
        let power = Power()
        let outcomes = try await library.services(
            files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: library.store, power: power)
        ).recovery.run()
        return (outcomes, power.calls.filter { $0.hasPrefix("flush") || $0.hasPrefix("finish") })
    }
    let move = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    #expect(try await run() == ([.completed(move.id)], ["flush(_:)", "finish done"]))
    let rename = try planRename(library, library.a, to: "C")
    try library.moveByHand("A", to: "C")
    #expect(try await run() == ([.completed(rename.id)], ["flush(_:)", "finish done"]))
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Its content is only in iCloud, so there is no checksum until the next move.
@Test func completesAMoveOfAnEditedPlaceholder() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), target = Location.folder(library.a.id, path: "Name.pdf")
    let entry = try plan(library, id, to: target)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: false)
    try library.files.makePlaceholder(library.url.appending(path: "A/Name.pdf"))
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    let document = try #require(try library.store.document(id))
    #expect(document.location == target && document.sha256 == nil && document.size != entry.size)
    library.files.state.withLock { $0.placeholders = [] }
    let undo = library.services().undo
    _ = try await undo.undo(try #require(try undo.undoableEntry(for: id)).id)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Otherwise two documents would share one file, and an undo of the first would take it away.
@Test func neverCompletesWithTheFileOfAnotherDocument() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "same")
    let target = Location.folder(library.a.id, path: "Name.pdf"), entry = try plan(library, id, to: target)
    let other = try await library.addDocument(at: target, content: "same", state: .filed)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "elsewhere.pdf")
    let before = library.checksums()
    guard case .neitherFound(entry.id, _, _) = try #require(try await library.services().recovery.run().first)
    else { Issue.record(); return }
    #expect(try library.store.document(id)?.state == .missing)
    try library.expectConsistentIndex(library.store, [other])
    #expect(library.checksums() == before)
}

@Test func completesAnUndoIntoTheInbox() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let before = library.checksums(), entry = try plan(library, id, to: .inbox(name: "Scan.pdf"), kind: .undo)
    try library.moveByHand("A/x.pdf", to: "_Inbox/Scan.pdf")
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    let document = try #require(try library.store.document(id))
    #expect(document.state == .review && document.reasons == [.returnedByUndo])
    #expect(document.folderID == nil && document.filedAt == nil)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: A new scan with the same content

/// The move happened, but `done` could not be written. Then the same page is scanned again and
/// gets the old name, which is free. Both files have the same content.
@Test(arguments: [false, true], [false, true])
func tellsAnIdenticalScanFromTheOriginal(isIndexed: Bool, isMovedAway: Bool) async throws {
    let library = try TestLibrary()
    let first = try await library.addDocument(content: "same")
    let store = PoweredStore(base: library.store, power: Power(), refusedState: .done)
    await #expect(throws: Power.Cut.self) {
        try await library.services(store: store).filer
            .move(first, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    let entry = try #require(try library.store.plannedEntries().first)
    let second = isIndexed ? try await library.addDocument(content: "same") : nil
    if !isIndexed { try library.addFile("_Inbox/Scan 1.pdf", "same") }
    let scan = try library.files.entry(at: library.inbox.appending(path: "Scan 1.pdf"))
    if isMovedAway { try library.moveByHand("A/Name.pdf", to: "B/elsewhere.pdf") }
    let before = library.checksums(), paths = library.paths()

    let outcome = try await library.services().recovery.run()

    if isMovedAway {
        guard case .neitherFound(entry.id, _, _) = try #require(outcome.first) else { Issue.record("\(outcome)"); return }
        #expect(try library.store.document(first)?.state == .missing)
    } else {
        #expect(outcome == [.completed(entry.id)])
        try library.expectConsistentIndex(library.store, [first])
    }
    #expect(library.paths() == paths)
    #expect(try library.files.entry(at: library.inbox.appending(path: "Scan 1.pdf")) == scan)
    if let second {
        _ = try await library.services().filer
            .move(second, to: library.b.id, subfolder: nil, name: "Second.pdf", kind: .filing, trigger: .user)
        try library.expectConsistentIndex(library.store, isMovedAway ? [second] : [first, second])
    }
    #expect(library.checksums() == before)
}

/// The original was deleted by hand, so its file ID exists nowhere. Only the index tells that
/// the file with the same content is not the original.
@Test(arguments: [false, true])
func leavesTheFileOfAnotherDocumentAlone(isAtTarget: Bool) async throws {
    let library = try TestLibrary()
    let first = try await library.addDocument(content: "same")
    let target = Location.folder(library.a.id, path: "Name.pdf"), entry = try plan(library, first, to: target)
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    let second = try await library.addDocument(at: isAtTarget ? target : entry.source, content: "same")
    let before = library.checksums(), paths = library.paths()
    guard case .neitherFound(entry.id, _, _) = try #require(try await library.services().recovery.run().first)
    else { Issue.record(); return }
    #expect(library.paths() == paths)
    try library.expectConsistentIndex(library.store, [second])
    #expect(library.checksums() == before)
}

/// iCloud gave the original a new ID, and the old one exists nowhere.
@Test func recognizesTheContentOfTheOriginal() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "same"), before = library.checksums()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.addFile("_Inbox/new", "same")
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.moveByHand("_Inbox/new", to: "_Inbox/Scan 1.pdf")
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The user edits the document before the app starts again. It is still where the index says.
@Test(arguments: [false, true]) func leavesAnEditedOriginalInPlace(atomically: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let document = try library.store.document(id)
    let entry = try plan(library, id, to: .folder(library.b.id, path: "x.pdf"), kind: .correction)
    try library.edit("A/x.pdf", atomically: atomically)
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.leftInPlace(entry.id)])
    #expect(try library.store.document(id) == document)
    #expect(library.paths() == ["A/x.pdf"])
    _ = try await library.services().filer
        .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .correction, trigger: .user)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The same in the inbox, where the content has to be read again first. Nothing else may be
/// held up by it.
@Test(arguments: [JournalEntry.Kind.correction, .undo])
func holdsNothingUpAfterAnEditInTheInbox(kind: JournalEntry.Kind) async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(), entry = try plan(library, id, to: .folder(library.b.id, path: "x.pdf"), kind: kind)
    try library.edit("_Inbox/Scan 1.pdf", atomically: false)
    let before = library.checksums()
    #expect(try await services.recovery.run() == [.leftInPlace(entry.id)])
    #expect(try library.store.plannedEntries().isEmpty)
    _ = try await services.filer.renameFolder(library.a.id, to: "C")
    func file() async throws {
        _ = try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    }
    await #expect(throws: FilingError.contentChanged) { try await file() }
    // What reading it again does.
    var document = try #require(try library.store.document(id))
    document.sha256 = try await library.files.sha256(of: library.inbox.appending(path: "Scan 1.pdf"))
    try library.store.save(document)
    try await file()
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// A filing from a folder that is not the inbox is repeated with the current content.
@Test func repeatsAFilingOfAnEditedDocument() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .library(path: "x.pdf"))
    let entry = try plan(library, id, to: .folder(library.b.id, path: "x.pdf"))
    try library.edit("x.pdf", atomically: false)
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    #expect(library.paths() == ["B/x.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Upper and lower case

/// On most Macs both names find the same file.
@Test(arguments: [false, true])
func neverTakesOneFileForTwo(hasMoved: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "name.pdf"), state: .filed)
    let before = library.checksums()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
    if hasMoved { try library.moveByHand("A/name.pdf", to: "A/Name.pdf") }
    #expect(try await library.services().recovery.run() == [hasMoved ? .completed(entry.id) : .leftInPlace(entry.id)])
    #expect(try library.store.document(id)?.location == .folder(library.a.id, path: hasMoved ? "Name.pdf" : "name.pdf"))
    #expect(library.paths() == [hasMoved ? "A/Name.pdf" : "A/name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func treatsBothUnicodeFormsAsOneName() async throws {
    let library = try TestLibrary()
    let path = library.url.path() + "A/Beho\u{308}rde.pdf"
    #expect(FileManager.default.createFile(atPath: path, contents: Data("content".utf8)))
    let file = try #require(try library.files.entry(at: URL(filePath: path)))
    let id = DocumentID(), location = Location.folder(library.a.id, path: "Beh\u{F6}rde.pdf")
    try library.store.save(Document(
        id: id, state: .filed, location: location, originalName: "x", fileID: file.fileID, size: file.size,
        sha256: try await library.files.sha256(of: file.url), reasons: [], metadata: nil, folderID: nil,
        receivedAt: Date(), filedAt: nil))
    let before = library.checksums(), entry = try plan(library, id, to: location, kind: .correction)
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test(arguments: [false, true])
func neverTakesOneFolderForTwo(hasMoved: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let before = library.checksums(), entry = try planRename(library, library.a, to: "a")
    if hasMoved { try library.moveByHand("A", to: "a") }
    #expect(try await library.services().recovery.run() == [hasMoved ? .completed(entry.id) : .repeated(entry.id)])
    #expect(library.paths() == ["a/x.pdf"])
    #expect(try library.store.folders().first?.path == "a")
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Both and neither

@Test(arguments: ["the same", "another document"], [JournalEntry.Kind.filing, .correction, .undo])
func touchesNothingIfBothExist(content: String, kind: JournalEntry.Kind) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "the same")
    try library.addFile("A/Name.pdf", content)
    let before = library.checksums(), paths = library.paths()
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), kind: kind)
    #expect(try await library.services().recovery.run() == [.bothFound(entry.id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    let document = try #require(try library.store.document(id))
    #expect(document.state == .review && document.reasons.contains(.bothCopiesFound))
    #expect(document.location == entry.source)
    #expect(library.paths() == paths)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Two names for one file, made by hand in a terminal.
@Test func countsAHardLinkAsBoth() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    try FileManager.default.linkItem(
        at: library.inbox.appending(path: "Scan 1.pdf"), to: library.url.appending(path: "A/Name.pdf"))
    let before = library.checksums(), entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    #expect(try await library.services().recovery.run() == [.bothFound(entry.id)])
    #expect(library.checksums() == before)
}

@Test(arguments: [false, true])
func warnsIfNeitherExists(targetHasOtherContent: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "original")
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Beho\u{308}rde.pdf"))
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "elsewhere.pdf")
    if targetHasOtherContent { try library.addFile("A/Beho\u{308}rde.pdf", "ORIGINAL") }
    let before = library.checksums(), paths = library.paths()
    let outcome = try await library.services().recovery.run()
    #expect(outcome == [.neitherFound(
        entry.id, source: library.inbox.path(percentEncoded: false) + "Scan 1.pdf",
        target: library.url.path(percentEncoded: false) + "A/Beh\u{F6}rde.pdf")])
    #expect(try state(of: entry, in: library) == .failed)
    #expect(try library.store.document(id)?.state == .missing)
    #expect(library.paths() == paths)
    #expect(library.checksums() == before)
}

// MARK: A replaced file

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
        entry = try plan(library, id, to: target, kind: kind)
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
    #expect(try state(of: scene.entry, in: library) == .failed)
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
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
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
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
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
    let id = try await library.addDocument(content: "12345"), entry = try plan(library, id, to: .folder(library.a.id, path: "x.pdf"))
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.addFile("A/x.pdf", "54321")
    try await library.withoutAccess(to: "A/x.pdf") { () async throws in
        #expect(try await library.services().recovery.run() == [.fileReplaced(entry.id)])
    }
}

/// With something at both places, nobody can say more than that.
@Test func reportsBothIfTheTargetCannotBeRead() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(content: "12345"), entry = try plan(library, id, to: .folder(library.a.id, path: "x.pdf"))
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
    let target = Location.folder(library.a.id, path: name), entry = try plan(library, id, to: target)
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
    #expect(try state(of: entry, in: library) == .failed)
    #expect(library.paths() == paths && library.checksums() == before)
}

/// The finished move below has to be checked too, and the replaced file is not a lost move.
@Test func offersAReplacedFileAfterARestart() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer
        .move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"), kind: .correction)
    try library.moveByHand("B/x.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: true)
    let store = try library.restartedStore()
    #expect(try await library.services(store: store).recovery.run() == [.fileReplaced(entry.id)])
    #expect(try library.store.document(id)?.location == entry.target)
    #expect(try store.entriesToCheck().isEmpty)
}

// MARK: Folder renames

@Test func repeatsOrCompletesAFolderRename() async throws {
    for hasMoved in [false, true] {
        let library = try TestLibrary()
        let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
        let before = library.checksums(), entry = try planRename(library, library.a, to: "C")
        if hasMoved { try library.moveByHand("A", to: "C") }
        #expect(try await library.services().recovery.run() == [hasMoved ? .completed(entry.id) : .repeated(entry.id)])
        #expect(try library.store.folders().first?.path == "C")
        #expect(library.paths() == ["C/x.pdf"])
        try library.expectConsistentIndex(library.store, [id])
        #expect(library.checksums() == before)
    }
}

@Test func leavesTheUndoOfAFolderRenameInPlace() async throws {
    let library = try TestLibrary()
    let before = library.checksums(), entry = try planRename(library, library.a, to: "C", kind: .undo)
    #expect(try await library.services().recovery.run() == [.leftInPlace(entry.id)])
    try library.expectConsistentIndex(library.store, [])
    #expect(library.checksums() == before)
}

@Test func comparesFoldersByTheirID() async throws {
    let library = try TestLibrary()
    let both = try planRename(library, library.a, to: "C")
    try library.addFolder("C")
    try library.addFile("C/x.pdf")
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.bothFound(both.id)])
    #expect(try library.store.folders().first?.path == "A")
    // Now another folder has the name of the target, and the renamed one is gone.
    let neither = try planRename(library, library.a, to: "C")
    try library.moveByHand("A", to: "Elsewhere")
    guard case .neitherFound(neither.id, _, _) = try #require(try await library.services().recovery.run().first)
    else { Issue.record(); return }
    #expect(try state(of: both, in: library) == .notMoved && state(of: neither, in: library) == .failed)
    #expect(library.checksums() == before)
}

// MARK: Problems of recovery itself

@Test func oneProblemDoesNotStopTheOthers() async throws {
    let library = try TestLibrary()
    var ids: [DocumentID] = [], entries: [JournalEntry] = []
    for number in 1...3 {
        ids.append(try await library.addDocument(at: .inbox(name: "Scan \(number).pdf")))
        entries.append(try plan(library, ids[number - 1], to: .folder(library.a.id, path: "\(number).pdf")))
    }
    let before = library.checksums()
    try library.files.makePlaceholder(library.inbox.appending(path: "Scan 2.pdf"))
    #expect(try await library.services().recovery.run() == [.repeated(entries[0].id), .repeated(entries[2].id)])
    #expect(try library.store.plannedEntries() == [entries[1]])
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await library.services().recovery.run() == [.repeated(entries[1].id)])
    try library.expectConsistentIndex(library.store, ids)
    #expect(library.checksums() == before)
}

/// The caller has to know that the database does not work, but the others are settled first,
/// and a warning about them is not lost.
@Test func reportsAnErrorOfTheStoreWithTheOtherOutcomes() async throws {
    let library = try TestLibrary()
    let rename = try planRename(library, library.b, to: "C")
    try library.moveByHand("B", to: "Elsewhere")
    let stuck = try await library.addDocument(), other = try await library.addDocument(at: .inbox(name: "Scan 2.pdf"))
    let first = try plan(library, stuck, to: .folder(library.a.id, path: "1.pdf"))
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/1.pdf")
    let last = try plan(library, other, to: .folder(library.a.id, path: "2.pdf"), trigger: .automatic)
    let before = library.checksums()
    let store = PoweredStore(base: library.store, power: Power(), refusedState: .done)
    let error = await #expect(throws: RecoveryInterrupted.self) { try await library.services(store: store).recovery.run() }
    #expect(error?.underlyingError is Power.Cut)
    let folder = library.url.path(percentEncoded: false)
    #expect(error?.outcomes == [.neitherFound(rename.id, source: folder + "B", target: folder + "C"), .reprocess(other)])
    #expect(try library.store.plannedEntries() == [first])
    #expect(try state(of: rename, in: library) == .failed && state(of: last, in: library) == .notMoved)
    #expect(try await library.services().recovery.run() == [.completed(first.id)])
    #expect(library.checksums() == before)
}

/// The user chose another inbox meanwhile. The rename will never be allowed again, and an
/// open one would block every move.
@Test func closesARenameThatIsNotAllowedAnymore() async throws {
    let library = try TestLibrary()
    try library.addFolder("A/In")
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let before = library.checksums(), entry = try planRename(library, library.a, to: "C")
    let roots = Roots(library: library.url, inbox: library.url.appending(path: "A/In"))
    let filer = Filer(files: library.files, store: library.store, roots: roots, clock: { Date() })
    let recovery = Recovery(files: library.files, store: library.store, roots: roots, filer: filer)
    #expect(try await recovery.run() == [.leftInPlace(entry.id)])
    #expect(try state(of: entry, in: library) == .notMoved)
    try library.expectConsistentIndex(library.store, [id])
    _ = try await filer.move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .correction, trigger: .user)
    #expect(library.checksums() == before)
}

/// An unplugged disk must not turn every document into a missing one.
@Test func waitsForTheLibrary() async throws {
    let library = try TestLibrary(inboxInside: false)
    let id = try await library.addDocument()
    let before = library.checksums(), entry = try plan(library, id, to: .folder(library.a.id, path: "Name.pdf"))
    for folder in [library.url, library.inbox] {
        let away = library.root.appending(path: "away")
        try FileManager.default.moveItem(at: folder, to: away)
        await #expect(throws: FilingError.store(.notFound)) { try await library.services().recovery.run() }
        #expect(try library.store.plannedEntries() == [entry])
        try FileManager.default.moveItem(at: away, to: folder)
    }
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Crashes

enum Operation: String, CaseIterable, Sendable {
    case filing, correction, undo, folderRename
    /// The file was edited, and the subfolder it returns to is a renamed folder now.
    case undoAfterChanges
}

/// A library in which one operation is about to run.
private struct Scene {
    let library: TestLibrary
    let operation: Operation
    let documents: [DocumentID]
    let undoable: JournalEntry?
    let before: [String: Int]

    /// - Parameter isTaken: The first name of the target is taken.
    init(_ operation: Operation, isTaken: Bool) async throws {
        self.operation = operation
        library = try TestLibrary()
        let id = try await library.addDocument()
        // The test files of the undo go back to the name in the inbox.
        let services = library.services()
        if operation != .filing {
            _ = try await services.filer
                .move(id, to: library.a.id, subfolder: "2025", name: "Name.pdf", kind: .filing, trigger: .user)
        }
        var year = Folder(
            id: FolderID(), path: "A/2025", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
        if operation == .undoAfterChanges {
            _ = try await services.filer
                .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
            try library.store.save(year)
            year = try await services.filer.renameFolder(year.id, to: "2026")
            try library.edit("B/Name.pdf", atomically: true)
        }
        undoable = operation == .undo || operation == .undoAfterChanges ? try services.undo.undoableEntry(for: id) : nil
        var documents = [id]
        if isTaken, operation != .folderRename {
            let taken: Location = switch operation {
            case .filing: .folder(library.a.id, path: "Name.pdf")
            case .correction: .folder(library.b.id, path: "Name.pdf")
            case .undoAfterChanges: .folder(year.id, path: "Name.pdf")
            default: .inbox(name: "Scan 1.pdf")
            }
            documents.append(try await library.addDocument(at: taken, state: .filed))
        }
        self.documents = documents
        before = library.checksums()
    }

    func run(_ services: Services) async throws {
        switch operation {
        case .filing:
            _ = try await services.filer
                .move(documents[0], to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
        case .correction:
            _ = try await services.filer
                .move(documents[0], to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
        case .undo, .undoAfterChanges: _ = try await services.undo.undo(try #require(undoable).id)
        case .folderRename: _ = try await services.filer.renameFolder(library.a.id, to: "C")
        }
    }

    /// The app starts again: a new connection, new objects, working files.
    func recover() async throws -> [RecoveryOutcome] {
        try await library.services(store: library.reopenedStore()).recovery.run()
    }

    func expectNothingLost(_ comment: Comment) async throws {
        // The index learns of an edited file when it moves.
        let isUnread = try operation == .undoAfterChanges && library.store.document(documents[0])?.folderID == library.b.id
        try library.expectConsistentIndex(library.store, isUnread ? Array(documents.dropFirst()) : documents)
        #expect(library.checksums() == before, comment)
        // Whatever happened, the way back is open.
        let undo = library.services().undo
        while let entry = try undo.undoableEntry(for: documents[0]) { _ = try await undo.undo(entry.id) }
        guard case .inbox = try library.store.document(documents[0])?.location else { Issue.record(comment); return }
        try library.expectConsistentIndex(library.store, documents)
        #expect(library.checksums() == before, comment)
    }
}

@Test(arguments: Operation.allCases, FaultPoint.allCases)
func recoversFromEveryFaultPoint(operation: Operation, point: FaultPoint) async throws {
    // Only documents get a second name.
    if operation == .folderRename, point == .afterRetarget { return }
    let scene = try await Scene(operation, isTaken: point == .afterRetarget), library = scene.library
    let power = Power()
    let services = library.services(
        files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: library.store, power: power),
        fault: { if $0 == point { power.cut() } })
    await #expect(throws: Power.Cut.self) { try await scene.run(services) }
    let entry = try #require(try library.store.plannedEntries().first)

    let outcome = try await scene.recover()

    let hasMoved = point == .afterMove || point == .beforeDone
    let isRepeated = operation == .filing || operation == .folderRename
    #expect(outcome == [hasMoved ? .completed(entry.id) : isRepeated ? .repeated(entry.id) : .leftInPlace(entry.id)])
    try await scene.expectNothingLost("\(operation) \(point)")
}

/// Stops before every single call to the file system and the database, which is also right
/// after the call before it.
@Test(arguments: Operation.allCases, [false, true])
func survivesAStopAtEveryCall(operation: Operation, isTaken: Bool) async throws {
    var calls = 0
    while true {
        let scene = try await Scene(operation, isTaken: isTaken), library = scene.library
        let power = Power(calls: calls)
        try? await scene.run(library.services(
            files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: library.store, power: power)))
        _ = try await scene.recover()
        try await scene.expectNothingLost("\(operation), \(calls) calls")
        if power.isOn { break }
        calls += 1
    }
    #expect(calls > 5)
}

/// The same for recovery, after a stop at each fault point.
@Test(arguments: Operation.allCases, FaultPoint.allCases)
func recoverySurvivesAStopAtEveryCall(operation: Operation, point: FaultPoint) async throws {
    if operation == .folderRename, point == .afterRetarget { return }
    var calls = 0
    while true {
        let scene = try await Scene(operation, isTaken: point == .afterRetarget), library = scene.library
        let first = Power(), second = Power(calls: calls)
        try? await scene.run(library.services(
            files: PoweredFiles(base: library.files, power: first), store: PoweredStore(base: library.store, power: first),
            fault: { if $0 == point { first.cut() } }))
        _ = try? await library.services(
            files: PoweredFiles(base: library.files, power: second),
            store: PoweredStore(base: library.reopenedStore(), power: second)).recovery.run()
        _ = try await scene.recover()
        if operation == .filing {
            #expect(try library.store.document(scene.documents[0])?.state == .filed, "the user's decision was lost")
        }
        if operation == .folderRename { #expect(try library.store.folders().first?.path == "C") }
        try await scene.expectNothingLost("\(operation) \(point), \(calls) calls")
        if second.isOn { break }
        calls += 1
    }
    #expect(calls > 5)
}

/// The user edits the document between the crash and the next launch, and recovery is stopped
/// before every single call.
@Test(arguments: [Operation.filing, .correction, .undo, .undoAfterChanges], FaultPoint.allCases)
func recoversAnEditedDocumentAfterAStopAtEveryCall(operation: Operation, point: FaultPoint) async throws {
    var calls = 0
    while true {
        let scene = try await Scene(operation, isTaken: point == .afterRetarget), library = scene.library
        let first = Power(), second = Power(calls: calls), id = scene.documents[0]
        try? await scene.run(library.services(
            files: PoweredFiles(base: library.files, power: first), store: PoweredStore(base: library.store, power: first),
            fault: { if $0 == point { first.cut() } }))
        let entry = try #require(try library.store.plannedEntries().first), folders = try library.store.folders()
        let file = try #require(try [entry.source, entry.target].compactMap { library.roots.url(for: $0, folders: folders) }
            .first { try library.files.entry(at: $0)?.fileID == entry.fileID })
        try Data("edited \(UUID())".utf8).write(to: file)
        let before = library.checksums()

        _ = try? await library.services(
            files: PoweredFiles(base: library.files, power: second),
            store: PoweredStore(base: library.reopenedStore(), power: second)).recovery.run()
        _ = try await scene.recover()

        let hasMoved = point == .afterMove || point == .beforeDone
        let document = try #require(try library.store.document(id))
        #expect(document.location == (hasMoved ? entry.target : entry.source) && document.state != .missing)
        // A document that did not move is read again, or when it moves.
        try library.expectConsistentIndex(library.store, hasMoved ? scene.documents : Array(scene.documents.dropFirst()))
        let undo = library.services().undo
        while let entry = try undo.undoableEntry(for: id) { _ = try await undo.undo(entry.id) }
        guard case .inbox = try library.store.document(id)?.location else { Issue.record(); return }
        #expect(library.checksums() == before, "\(operation) \(point), \(calls) calls")
        if second.isOn { break }
        calls += 1
    }
    #expect(calls > 5)
}
