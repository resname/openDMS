import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// A power failure cannot be made in a test. What it leaves behind can: the journal says `done`,
/// but the file is still at its old place, and the Mac was started again.
private struct Filed {
    let library = try! TestLibrary()
    let id: DocumentID
    let before: [String: Int]
    var services: Services { library.services() }

    /// A document that went from the inbox to `A`, and then perhaps to `B`.
    init(isCorrected: Bool = false) async throws {
        id = try await library.addDocument()
        before = library.checksums()
        _ = try await library.services().filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
        if isCorrected { try await correct() }
    }

    func correct() async throws {
        _ = try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "Better.pdf", kind: .correction, trigger: .user)
    }

    /// Newest first.
    func journal() throws -> [JournalEntry] { try library.store.journal(for: id) }
    func document() throws -> Document { try #require(try library.store.document(id)) }
    func recover(_ store: (any Store)? = nil) async throws -> [RecoveryOutcome] {
        try await library.services(store: store ?? library.restartedStore()).recovery.run()
    }

    /// The document was found at this place, and nothing else happened.
    func expect(
        _ location: Location, _ states: [JournalEntry.State], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let document = try document()
        #expect(document.location == location, sourceLocation: sourceLocation)
        #expect(document.state == .review && document.reasons == [.foundAtOldPlace], sourceLocation: sourceLocation)
        let folder: FolderID? = if case .folder(let id, _) = location { id } else { nil }
        #expect(document.folderID == folder, sourceLocation: sourceLocation)
        #expect(try journal().map(\.state) == states, sourceLocation: sourceLocation)
        try library.expectConsistentIndex(library.store, [id], sourceLocation: sourceLocation)
        try await expectNothingLeft(sourceLocation: sourceLocation)
        #expect(library.checksums() == before, sourceLocation: sourceLocation)
    }

    /// Every note is gone, also for the restart after the next one.
    func expectNothingLeft(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try library.restartedStore().entriesToCheck().isEmpty, sourceLocation: sourceLocation)
        let document = try library.store.document(id), journal = try journal(), paths = library.paths()
        #expect(try await recover() == [], sourceLocation: sourceLocation)
        #expect(try library.store.document(id) == document && self.journal() == journal, sourceLocation: sourceLocation)
        #expect(library.paths() == paths, sourceLocation: sourceLocation)
    }
}

private let scan = Location.inbox(name: "Scan 1.pdf")

// MARK: Documents

@Test(arguments: [false, true])
func findsADocumentWhoseMoveWasLost(isPlaceholder: Bool) async throws {
    let filed = try await Filed(), library = filed.library, entry = try filed.journal()[0]
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    let file = try library.files.entry(at: library.inbox.appending(path: "Scan 1.pdf"))
    if isPlaceholder { try library.files.makePlaceholder(library.inbox.appending(path: "Scan 1.pdf")) }
    #expect(try await filed.recover() == [.foundAtOldPlace(entry.id)])
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
    library.files.state.withLock { $0.placeholders = [] }
    try await filed.expect(scan, [.notMoved])
    #expect(try filed.document().filedAt == nil)
    #expect(try library.files.entry(at: library.inbox.appending(path: "Scan 1.pdf")) == file)
    // The move does not count anymore, and the user can file the document again.
    #expect(try filed.services.undo.undoableEntry(for: filed.id) == nil)
    await #expect(throws: FilingError.notUndoable) { try await filed.services.undo.undo(entry.id) }
    _ = try await filed.services.filer
        .move(filed.id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    try library.expectConsistentIndex(library.store, [filed.id])
}

@Test func changesNothingIfTheMoveIsOnTheDisk() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    let document = try filed.document(), journal = try filed.journal()
    #expect(try library.restartedStore().entriesToCheck() == journal)
    #expect(try await filed.recover() == [])
    #expect(try filed.document() == document && filed.journal() == journal)
    try await filed.expectNothingLeft()
}

/// Without a restart, somebody moved the file by hand.
@Test func checksNothingInTheSameBootSession() async throws {
    let filed = try await Filed(), library = filed.library
    let document = try filed.document(), journal = try filed.journal()
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    #expect(try await filed.recover(library.reopenedStore()) == [])
    #expect(try filed.document() == document && filed.journal() == journal)
    #expect(try library.restartedStore().entriesToCheck() == journal)
}

@Test(arguments: [1, 2]) func findsADocumentAfterSeveralMoves(lost: Int) async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library, journal = try filed.journal()
    try library.moveByHand("B/Better.pdf", to: lost == 1 ? "A/Name.pdf" : "_Inbox/Scan 1.pdf")
    #expect(try await filed.recover() == [.foundAtOldPlace(journal[lost - 1].id)])
    let inA = Location.folder(library.a.id, path: "Name.pdf")
    try await filed.expect(lost == 1 ? inA : scan, lost == 1 ? [.notMoved, .done] : [.notMoved, .notMoved])
    if lost == 1 {
        #expect(try filed.document().filedAt != nil)
        #expect(try await filed.services.undo.undo(journal[1].id).location == scan)
        #expect(library.checksums() == filed.before)
    }
}

/// The move that it took back can be undone again.
@Test func findsADocumentWhoseUndoWasLost() async throws {
    let filed = try await Filed(), library = filed.library, filing = try filed.journal()[0]
    _ = try await filed.services.undo.undo(filing.id)
    #expect(try filed.services.undo.undoableEntry(for: filed.id) == nil)
    let undo = try filed.journal()[0]
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    #expect(try await filed.recover() == [.foundAtOldPlace(undo.id)])
    try await filed.expect(.folder(library.a.id, path: "Name.pdf"), [.notMoved, .done])
    #expect(try filed.services.undo.undoableEntry(for: filed.id)?.id == filing.id)
    #expect(try await filed.services.undo.undo(filing.id).location == scan)
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The document came from the inbox and is there again. Whether two moves or none were lost
/// makes no difference.
@Test func changesNothingIfTheFileIsWhereTheIndexSays() async throws {
    let filed = try await Filed()
    _ = try await filed.services.undo.undo(try filed.journal()[0].id)
    let document = try filed.document()
    #expect(try await filed.recover() == [])
    #expect(try filed.document() == document && filed.journal().map(\.state) == [.done, .done])
    try await filed.expectNothingLeft()
}

@Test func readsAnEditedDocumentAgain() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    try library.moveByHand("B/Better.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: false)
    #expect(try await filed.recover().count == 1)
    #expect(try filed.document().sha256 != filed.journal()[0].sha256)
    try library.expectConsistentIndex(library.store, [filed.id])
}

enum Fate: CaseIterable, Sendable { case movedElsewhere, deleted, replacedAtTheNewPlace, replacedAtTheOldPlace, bothPlaces }

/// Nothing of this comes from a power failure, and the comparison with the library handles it.
@Test(arguments: Fate.allCases) func changesNothingInEveryOtherCase(fate: Fate) async throws {
    let filed = try await Filed(), library = filed.library
    let document = try filed.document(), journal = try filed.journal()
    switch fate {
    case .movedElsewhere: try library.moveByHand("A/Name.pdf", to: "B/elsewhere.pdf")
    case .deleted: try FileManager.default.removeItem(at: library.url.appending(path: "A/Name.pdf"))
    case .replacedAtTheNewPlace: try library.edit("A/Name.pdf", atomically: true)
    case .replacedAtTheOldPlace:
        try library.moveByHand("A/Name.pdf", to: "B/elsewhere.pdf")
        try library.addFile("_Inbox/Scan 1.pdf")
    case .bothPlaces:
        try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
        try library.addFile("A/Name.pdf")
    }
    let before = library.checksums(), paths = library.paths()
    #expect(try await filed.recover() == [])
    #expect(try filed.document() == document && filed.journal() == journal)
    #expect(library.paths() == paths && library.checksums() == before)
    try await filed.expectNothingLeft()
}

/// The first document made room for the second one. Both moves were lost, so the place of the
/// second one is taken by a file that is known to be the first one.
@Test func findsTwoDocumentsThatFollowedEachOther() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    let second = try await library.addDocument(at: .inbox(name: "Scan 2.pdf")), before = library.checksums()
    _ = try await filed.services.filer
        .move(second, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 2.pdf")
    try library.moveByHand("B/Better.pdf", to: "A/Name.pdf")
    let lost = [try library.store.journal(for: second)[0].id, try filed.journal()[0].id]
    #expect(try await filed.recover() == lost.map { .foundAtOldPlace($0) })
    #expect(try library.store.document(second)?.location == .inbox(name: "Scan 2.pdf"))
    #expect(try filed.document().location == .folder(library.a.id, path: "Name.pdf"))
    try library.expectConsistentIndex(library.store, [filed.id, second])
    #expect(library.checksums() == before)
}

/// On most Macs, the new name finds the file too.
@Test(arguments: [false, true]) func noticesALostChangeOfCase(isLost: Bool) async throws {
    let filed = try await Filed(), library = filed.library
    for name in ["\u{E4}mter.pdf", "\u{C4}mter.pdf"] {
        _ = try await filed.services.filer
            .move(filed.id, to: library.a.id, subfolder: nil, name: name, kind: .correction, trigger: .user)
    }
    let entry = try filed.journal()[0]
    if isLost { try library.moveByHand("A/\u{C4}mter.pdf", to: "A/\u{E4}mter.pdf") }
    #expect(try await filed.recover() == (isLost ? [.foundAtOldPlace(entry.id)] : []))
    #expect(try filed.document().location == .folder(library.a.id, path: isLost ? "\u{E4}mter.pdf" : "\u{C4}mter.pdf"))
    try library.expectConsistentIndex(library.store, [filed.id])
    try await filed.expectNothingLeft()
}

/// The check had to wait, and meanwhile the document was moved again. So it had arrived.
@Test func trustsALaterMove() async throws {
    let filed = try await Filed(), library = filed.library, store = try library.restartedStore()
    _ = try await library.services(store: store).filer
        .move(filed.id, to: library.b.id, subfolder: nil, name: "Better.pdf", kind: .correction, trigger: .user)
    try library.moveByHand("B/Better.pdf", to: "_Inbox/Scan 1.pdf")
    let document = try filed.document(), journal = try filed.journal()
    #expect(try store.entriesToCheck() == [journal[1]])
    #expect(try await filed.recover(store) == [])
    #expect(try filed.document() == document && filed.journal() == journal)
    #expect(try store.entriesToCheck().isEmpty)
}

// MARK: Folders

/// One document is known through the folder, one through a folder inside it that is not in the
/// list, and one through a configured folder inside it.
@Test func findsAFolderWhoseRenameWasLost() async throws {
    let filed = try await Filed(), library = filed.library
    try library.addFolder("A/N")
    try library.addFolder("A/2025")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let inYear = try await library.addDocument(at: .folder(library.a.id, path: "2025/x.pdf"), state: .filed)
    let inNested = try await library.addDocument(at: .folder(nested.id, path: "y.pdf"), state: .filed)
    let ids = [filed.id, inYear, inNested], before = library.checksums()
    let documents = try ids.map { try library.store.document($0) }
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.journal(before: nil, limit: 1).first)
    try library.moveByHand("C", to: "A")

    #expect(try await filed.recover() == [.foundAtOldPlace(rename.id)])

    #expect(try library.store.folders().map(\.path) == ["A", "B", "A/N"])
    #expect(try ids.map { try library.store.document($0) } == documents)
    #expect(try library.store.journal(before: nil, limit: 9).map(\.state) == [.notMoved, .done])
    try library.expectConsistentIndex(library.store, ids)
    #expect(library.checksums() == before)
    try await filed.expectNothingLeft()
    await #expect(throws: FilingError.notUndoable) { try await filed.services.undo.undoFolderRename(rename.id) }
    #expect(try await filed.services.undo.undo(try filed.journal()[0].id).location == scan)
}

@Test func findsAFolderWhoseLastRenamesWereLost() async throws {
    let filed = try await Filed(), library = filed.library
    for name in ["C", "D"] { _ = try await filed.services.filer.renameFolder(library.a.id, to: name) }
    let renames = try library.store.journal(before: nil, limit: 2)
    _ = try await filed.services.undo.undoFolderRename(renames[0].id)
    let undo = try #require(try library.store.journal(before: nil, limit: 1).first)
    // Only the undo was lost.
    try library.moveByHand("C", to: "D")
    #expect(try await filed.recover() == [.foundAtOldPlace(undo.id)])
    #expect(try library.store.folders()[0].path == "D")
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(try await filed.services.undo.undoFolderRename(renames[0].id).path == "C")
    #expect(try await filed.services.undo.undoFolderRename(renames[1].id).path == "A")
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The folder and what is in it depend on each other: a folder, the folder in it, and the document.
@Test(arguments: [false, true]) func findsEverythingInNestedFolders(isOuterFirst: Bool) async throws {
    let library = try TestLibrary(), filer = library.services().filer
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed), before = library.checksums()
    let steps = [(library.a.id, "C"), (nested.id, "M")]
    for (folder, name) in isOuterFirst ? steps : steps.reversed() { _ = try await filer.renameFolder(folder, to: name) }
    _ = try await filer.move(id, to: nested.id, subfolder: nil, name: "y.pdf", kind: .correction, trigger: .user)
    try library.moveByHand("C/M/y.pdf", to: "C/M/x.pdf")
    try library.moveByHand("C/M", to: "C/N")
    try library.moveByHand("C", to: "A")

    let outcomes = try await library.services(store: library.restartedStore()).recovery.run()

    #expect(outcomes.count == 3)
    #expect(outcomes.last == .foundAtOldPlace(try library.store.journal(for: id)[0].id))
    #expect(try library.store.folders().map(\.path) == ["A", "B", "A/N"])
    #expect(try library.store.document(id)?.location == .folder(nested.id, path: "x.pdf"))
    #expect(try library.store.journal(before: nil, limit: 9).allSatisfy { $0.state == .notMoved })
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// As for a document: the later rename started where the first one ended.
@Test func trustsALaterRename() async throws {
    let library = try TestLibrary(), store = try library.restartedStore()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    _ = try await library.services(store: store).filer.renameFolder(library.a.id, to: "D")
    try library.moveByHand("D", to: "A")
    let folders = try library.store.folders(), journal = try library.store.entries(after: 0)
    #expect(try await library.services(store: store).recovery.run() == [])
    #expect(try library.store.folders() == folders && library.store.entries(after: 0) == journal)
    #expect(try store.entriesToCheck().isEmpty)
}

/// The old place of the document is in a folder that was renamed afterwards, and that is on the disk.
@Test func followsARenameToTheOldPlace() async throws {
    let filed = try await Filed(), library = filed.library
    for (folder, name) in [(library.a, "2025"), (library.b, nil)] as [(Folder, String?)] {
        _ = try await filed.services.filer
            .move(filed.id, to: folder.id, subfolder: name, name: "x.pdf", kind: .correction, trigger: .user)
    }
    let year = Folder(id: FolderID(), path: "A/2025", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(year)
    _ = try await filed.services.filer.renameFolder(year.id, to: "2026")
    try library.moveByHand("B/x.pdf", to: "A/2026/x.pdf")
    #expect(try await filed.recover() == [.foundAtOldPlace(try filed.journal()[0].id)])
    try await filed.expect(.folder(year.id, path: "x.pdf"), [.notMoved, .done, .done])
}

/// `A` made room for `B`. While only one of them is back in the index, both have the same path.
@Test func findsFoldersThatFollowedEachOther() async throws {
    let library = try TestLibrary(), filer = library.services().filer
    let inA = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let inB = try await library.addDocument(at: .folder(library.b.id, path: "x.pdf"), state: .filed)
    let before = library.checksums(), documents = try [inA, inB].map { try library.store.document($0) }
    _ = try await filer.renameFolder(library.a.id, to: "C")
    _ = try await filer.renameFolder(library.b.id, to: "A")
    try library.moveByHand("A", to: "B")
    try library.moveByHand("C", to: "A")
    #expect(try await library.services(store: library.restartedStore()).recovery.run().count == 2)
    #expect(try library.store.folders().map(\.path) == ["A", "B"])
    #expect(try [inA, inB].map { try library.store.document($0) } == documents)
    try library.expectConsistentIndex(library.store, [inA, inB])
    #expect(library.checksums() == before)
}

/// The user gave the free name to another folder. Two folders with one path would mix up
/// their documents.
@Test func neverGivesTwoFoldersOnePath() async throws {
    let library = try TestLibrary()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    try library.moveByHand("C", to: "A")
    let other = Folder(id: FolderID(), path: "a", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(other)
    let folders = try library.store.folders()
    #expect(try await library.services(store: library.restartedStore()).recovery.run() == [])
    #expect(try library.store.folders() == folders)
    #expect(try library.store.journal(before: nil, limit: 9).map(\.state) == [.done])
    #expect(try library.restartedStore().entriesToCheck().isEmpty)
}

@Test func leavesAFolderThatWasMovedByHand() async throws {
    let filed = try await Filed(), library = filed.library
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    try library.moveByHand("C", to: "Elsewhere")
    let folders = try library.store.folders(), document = try filed.document(), journal = try filed.journal()
    #expect(try await filed.recover() == [])
    #expect(try library.store.folders() == folders)
    #expect(try filed.document() == document && filed.journal() == journal)
    try await filed.expectNothingLeft()
}

// MARK: What cannot be checked now

/// One folder without access holds nothing else up, and its documents are checked later.
@Test(arguments: [false, true]) func waitsForAFolderThatCannotBeRead(isPlaceholder: Bool) async throws {
    let filed = try await Filed(), library = filed.library
    let other = try await library.addDocument(at: .inbox(name: "Scan 2.pdf")), before = library.checksums()
    _ = try await filed.services.filer
        .move(other, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let entry = try filed.journal()[0], second = try library.store.journal(for: other)[0]
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    try library.moveByHand("B/x.pdf", to: "_Inbox/Scan 2.pdf")
    let planned = try await library.addDocument(at: .inbox(name: "Scan 3.pdf"))
    let move = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .filing, trigger: .automatic, documentID: planned, folderID: nil,
        source: .inbox(name: "Scan 3.pdf"), target: .folder(library.b.id, path: "z.pdf"),
        fileID: try #require(try library.store.document(planned)).fileID, size: 1, sha256: "", undoes: nil, state: .planned,
        createdAt: Date(), finishedAt: nil))
    let document = try filed.document(), store = try library.restartedStore()

    func run() async throws -> [RecoveryOutcome] { try await filed.recover(store) }
    if isPlaceholder {
        try library.files.makePlaceholder(library.url.appending(path: "A"))
        #expect(try await run() == [.foundAtOldPlace(second.id), .reprocess(planned)])
        #expect(library.files.state.withLock { $0.downloads.map(\.lastPathComponent) }.contains("A"))
        #expect(try store.entriesToCheck() == [entry])
        library.files.state.withLock { $0.placeholders = [] }
    } else {
        try await library.withoutAccess(to: "A") { () async throws in
            #expect(try await run() == [.foundAtOldPlace(second.id), .reprocess(planned)])
            #expect(try await run() == [])
            #expect(try store.entriesToCheck() == [entry])
        }
    }
    #expect(try filed.document() == document)
    #expect(try library.store.journal(for: planned).map(\.id) == [move.id])
    #expect(try await run() == [.foundAtOldPlace(entry.id)])
    try library.expectConsistentIndex(library.store, [filed.id, other, planned])
    #expect(library.checksums().filter { before.keys.contains($0.key) } == before)
}

/// The place of a renamed folder is unclear, so nobody knows where its documents should be.
@Test func waitsForTheFolderOfADocument() async throws {
    let library = try TestLibrary(), filer = library.services().filer
    try library.addFolder("B/N")
    let nested = Folder(id: FolderID(), path: "B/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(), before = library.checksums()
    _ = try await filer.renameFolder(library.a.id, to: "C")
    _ = try await filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    _ = try await filer.move(id, to: library.a.id, subfolder: nil, name: "y.pdf", kind: .correction, trigger: .user)
    _ = try await filer.renameFolder(nested.id, to: "M")
    try library.moveByHand("C/y.pdf", to: "C/x.pdf")
    try library.moveByHand("C", to: "A")
    let store = try library.restartedStore(), entries = try store.entriesToCheck()

    // The database refuses the change of the folder.
    let refusing = PoweredStore(base: store, power: Power(), refusedState: .notMoved)
    let error = await #expect(throws: RecoveryInterrupted.self) { try await library.services(store: refusing).recovery.run() }
    #expect(error?.outcomes == [])
    // Only the folder that is where it belongs is settled.
    #expect(try store.entriesToCheck() == Array(entries.dropFirst()))

    #expect(try await library.services(store: store).recovery.run()
        == [.foundAtOldPlace(entries[3].id), .foundAtOldPlace(entries[1].id)])
    #expect(try library.store.document(id)?.location == .folder(library.a.id, path: "x.pdf"))
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func checksNothingWithoutTheLibrary() async throws {
    let filed = try await Filed(), library = filed.library, away = library.root.appending(path: "away")
    let document = try filed.document(), journal = try filed.journal()
    try FileManager.default.moveItem(at: library.url, to: away)
    let store = try library.restartedStore()
    // Nothing was interrupted, so there is nothing to warn about.
    #expect(try await filed.recover(store) == [])
    #expect(try store.entriesToCheck() == journal && filed.document() == document)
    try FileManager.default.moveItem(at: away, to: library.url)
    #expect(try await filed.recover(store) == [])
    #expect(try store.entriesToCheck().isEmpty)
}

// MARK: With an interrupted move on top

private func plan(_ filed: Filed, to target: Location, kind: JournalEntry.Kind, undoes: JournalID? = nil) throws -> JournalEntry {
    let document = try filed.document()
    return try filed.library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: filed.id, folderID: nil,
        source: document.location, target: target, fileID: document.fileID, size: document.size, sha256: document.sha256,
        undoes: undoes, state: .planned, createdAt: Date(), finishedAt: nil))
}

/// The power failed during a correction, and the filing before it was lost as well. Alone, the
/// correction would look as if the document were gone.
@Test func findsADocumentUnderAnInterruptedMove() async throws {
    let filed = try await Filed(), library = filed.library, filing = try filed.journal()[0]
    _ = try plan(filed, to: .folder(library.b.id, path: "Better.pdf"), kind: .correction)
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    #expect(try await filed.recover() == [.foundAtOldPlace(filing.id)])
    try await filed.expect(scan, [.failed, .notMoved])
}

/// The interrupted move has to wait for a download, and so does the finished one below it.
@Test func waitsWithTheInterruptedMove() async throws {
    let filed = try await Filed(), library = filed.library, filing = try filed.journal()[0], document = try filed.document()
    let correction = try plan(filed, to: .folder(library.b.id, path: "Better.pdf"), kind: .correction)
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    try library.files.makePlaceholder(library.url.appending(path: "B"))
    let store = try library.restartedStore()
    #expect(try await filed.recover(store) == [])
    #expect(try store.plannedEntries() == [correction] && store.entriesToCheck() == [filing])
    #expect(try filed.document() == document)
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await filed.recover(store) == [.foundAtOldPlace(filing.id)])
    try await filed.expect(scan, [.failed, .notMoved])
}

@Test func findsAFolderUnderAnInterruptedRename() async throws {
    let filed = try await Filed(), library = filed.library
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    let lost = try #require(try library.store.entries(after: 0).first)
    let open = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "C"), target: .library(path: "D"), fileID: lost.fileID, size: 0, sha256: nil, undoes: nil,
        state: .planned, createdAt: Date(), finishedAt: nil))
    try library.moveByHand("C", to: "A")
    #expect(try await filed.recover() == [.foundAtOldPlace(lost.id)])
    #expect(try library.store.journal(before: nil, limit: 2).map(\.state) == [.failed, .notMoved])
    #expect(try library.store.journal(before: nil, limit: 1).map(\.id) == [open.id])
    #expect(try library.store.folders()[0].path == "A")
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

@Test(arguments: [false, true]) func settlesAnInterruptedMoveFirst(hasMoved: Bool) async throws {
    let filed = try await Filed(), library = filed.library
    let entry = try plan(filed, to: .folder(library.b.id, path: "Better.pdf"), kind: .correction)
    if hasMoved { try library.moveByHand("A/Name.pdf", to: "B/Better.pdf") }
    #expect(try await filed.recover() == [hasMoved ? .completed(entry.id) : .leftInPlace(entry.id)])
    #expect(try filed.document().state == .filed)
    #expect(try filed.journal().map(\.state) == [hasMoved ? .done : .notMoved, .done])
    // Only the move that was completed now has to be checked after the next restart.
    #expect(try library.restartedStore().entriesToCheck().map(\.id) == (hasMoved ? [entry.id] : []))
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The undo of a lost move leads to where the file is anyway.
@Test func completesTheUndoOfALostMove() async throws {
    let filed = try await Filed(), library = filed.library, filing = try filed.journal()[0]
    let undo = try plan(filed, to: scan, kind: .undo, undoes: filing.id)
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    #expect(try await filed.recover() == [.completed(undo.id)])
    #expect(try filed.document().reasons == [.returnedByUndo])
    #expect(try filed.journal().map(\.state) == [.done, .done])
    #expect(try filed.services.undo.undoableEntry(for: filed.id) == nil)
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The user's decision is carried out although the folder has its old name again.
@Test func repeatsAMoveIntoAFolderWhoseRenameWasLost() async throws {
    let library = try TestLibrary()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    let id = try await library.addDocument(), before = library.checksums()
    let document = try #require(try library.store.document(id))
    let move = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .filing, trigger: .user, documentID: id, folderID: nil,
        source: document.location, target: .folder(library.a.id, path: "Name.pdf"), fileID: document.fileID,
        size: document.size, sha256: document.sha256, undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
    try library.moveByHand("C", to: "A")
    let outcomes = try await library.services(store: library.restartedStore()).recovery.run()
    #expect(outcomes == [.foundAtOldPlace(rename.id), .repeated(move.id)])
    #expect(library.paths() == ["A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The documents inside are checked only when it is clear what the folder is called.
@Test func settlesAnInterruptedRenameBeforeTheDocuments() async throws {
    let filed = try await Filed(), library = filed.library
    _ = try await filed.services.filer
        .move(filed.id, to: library.a.id, subfolder: nil, name: "Next.pdf", kind: .correction, trigger: .user)
    let lost = try filed.journal()[0], item = try #require(try library.files.entry(at: library.url.appending(path: "A")))
    let rename = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "A"), target: .library(path: "C"), fileID: item.fileID, size: 0, sha256: nil, undoes: nil,
        state: .planned, createdAt: Date(), finishedAt: nil))
    try library.moveByHand("A/Next.pdf", to: "A/Name.pdf")
    try library.moveByHand("A", to: "C")
    #expect(try await filed.recover() == [.completed(rename.id), .foundAtOldPlace(lost.id)])
    #expect(library.paths() == ["C/Name.pdf"])
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

// MARK: Crashes

/// Recovery is stopped before every single call, and the next run finishes the work.
@Test func theCheckSurvivesAStopAtEveryCall() async throws {
    var calls = 0
    while true {
        let filed = try await Filed(isCorrected: true), library = filed.library, filer = library.services().filer
        let second = try await library.addDocument(at: .inbox(name: "Scan 2.pdf")), before = library.checksums()
        _ = try await filer.move(second, to: library.a.id, subfolder: "2025", name: "x.pdf", kind: .filing, trigger: .user)
        _ = try await filer.renameFolder(library.a.id, to: "C")
        _ = try plan(filed, to: .folder(library.a.id, path: "Next.pdf"), kind: .correction)
        try library.moveByHand("C", to: "A")
        try library.moveByHand("A/2025/x.pdf", to: "_Inbox/Scan 2.pdf")
        try library.moveByHand("B/Better.pdf", to: "_Inbox/Scan 1.pdf")

        let store = try library.restartedStore(), power = Power(calls: calls), paths = library.paths()
        _ = try? await library.services(
            files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: store, power: power)
        ).recovery.run()
        _ = try await library.services(store: store).recovery.run()

        #expect(try library.store.folders().map(\.path) == ["A", "B"], "\(calls) calls")
        #expect(try library.store.document(second)?.location == .inbox(name: "Scan 2.pdf"), "\(calls) calls")
        try await filed.expectAfterStop([.failed, .notMoved, .notMoved], paths, "\(calls) calls")
        try library.expectConsistentIndex(library.store, [filed.id, second])
        #expect(try library.restartedStore().entriesToCheck().isEmpty)
        #expect(library.checksums() == before, "\(calls) calls")
        if power.isOn { break }
        calls += 1
    }
    #expect(calls > 20)
}

extension Filed {
    fileprivate func expectAfterStop(_ states: [JournalEntry.State], _ paths: Set<String>, _ comment: Comment) async throws {
        #expect(try journal().map(\.state) == states, comment)
        #expect(try document().location == scan && document().state == .review, comment)
        #expect(try document().reasons == [.foundAtOldPlace], comment)
        #expect(library.paths() == paths, comment)
    }
}
