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

enum Fate: CaseIterable, Sendable { case movedElsewhere, deleted, replacedAtTheNewPlace, replacedAtTheOldPlace }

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
    }
    let before = library.checksums(), paths = library.paths()
    #expect(try await filed.recover() == [])
    #expect(try filed.document() == document && filed.journal() == journal)
    #expect(library.paths() == paths && library.checksums() == before)
    try await filed.expectNothingLeft()
}

/// The original is known by its ID, so the index follows it. The user has to look at the other file.
@Test func followsTheOriginalIfAStrangerIsAtTheNewPlace() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library, journal = try filed.journal()
    try library.moveByHand("B/Better.pdf", to: "A/Name.pdf")
    try library.addFile("B/Better.pdf", "a stranger's file")
    let before = library.checksums(), paths = library.paths()
    #expect(try await filed.recover() == [.foundAtOldPlace(journal[0].id)])
    let document = try filed.document()
    #expect(document.location == .folder(library.a.id, path: "Name.pdf") && document.state == .review)
    #expect(document.reasons == [.foundAtOldPlace, .bothCopiesFound])
    #expect(try filed.journal().map(\.state) == [.notMoved, .done])
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.paths() == paths && library.checksums() == before)
    try await filed.expectNothingLeft()
}

/// Reading a large file takes time, and the app can note something about the document meanwhile.
@Test func keepsWhatWasSavedDuringTheCheck() async throws {
    let filed = try await Filed(), library = filed.library
    try library.moveByHand("A/Name.pdf", to: "_Inbox/Scan 1.pdf")
    let files = TestFiles(beforeEntry: { url in
        guard url.lastPathComponent == "Scan 1.pdf", var document = try? library.store.document(filed.id) else { return }
        document.originalName = "saved meanwhile"
        try? library.store.save(document)
    })
    _ = try await library.services(files: files, store: library.restartedStore()).recovery.run()
    #expect(try filed.document().originalName == "saved meanwhile")
    try await filed.expect(scan, [.notMoved])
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

/// Each folder has the old name of another one, and none can be corrected alone. Everything is in
/// a folder whose rename was lost as well.
private struct Ring {
    let library = try! TestLibrary()
    var folders: [Folder] = []
    var documents: [DocumentID] = []
    let before: [String: Int]
    let index: [Document?]

    init(count: Int) async throws {
        let filer = library.services().filer
        for name in (1...count).map({ "A/\($0)" }) {
            try library.addFolder(name)
            try library.addFolder(name + "/N")
            for path in [name, name + "/N"] {
                let folder = Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: true)
                try library.store.save(folder)
                documents.append(try await library.addDocument(at: .folder(folder.id, path: "x.pdf"), state: .filed))
                if path == name { folders.append(folder) }
            }
        }
        before = library.checksums()
        index = try documents.map { [library] in try library.store.document($0) }
        _ = try await filer.renameFolder(folders[0].id, to: "T")
        for number in 1..<count { _ = try await filer.renameFolder(folders[number].id, to: "\(number)") }
        _ = try await filer.renameFolder(folders[0].id, to: "\(count)")
        _ = try await filer.renameFolder(library.a.id, to: "C")
        // Nothing of this reached the disk.
        try library.moveByHand("C", to: "A")
        try library.moveByHand("A/\(count)", to: "A/T")
        for number in (1..<count).reversed() { try library.moveByHand("A/\(number)", to: "A/\(number + 1)") }
        try library.moveByHand("A/T", to: "A/1")
    }

    func expectCorrected(_ comment: Comment? = nil) throws {
        let paths = (1...folders.count).flatMap { ["A/\($0)", "A/\($0)/N"] }
        #expect(try library.store.folders().map(\.path) == ["A", "B"] + paths, comment)
        #expect(try documents.map { try library.store.document($0) } == index, comment)
        #expect(try library.store.entries(after: 0).allSatisfy { $0.state == .notMoved }, comment)
        #expect(try library.restartedStore().entriesToCheck().isEmpty, comment)
        try library.expectConsistentIndex(library.store, documents)
        #expect(library.checksums() == before, comment)
    }
}

@Test(arguments: [2, 3]) func findsFoldersThatSwappedTheirNames(count: Int) async throws {
    let ring = try await Ring(count: count), library = ring.library, renames = try library.store.entries(after: 0)
    let outcomes = try await library.services(store: library.restartedStore()).recovery.run()
    // One for each folder: its oldest rename.
    let oldest = [renames[0]] + renames.dropFirst(2)
    #expect(outcomes.count == count + 1 && oldest.allSatisfy { outcomes.contains(.foundAtOldPlace($0.id)) })
    try ring.expectCorrected()
    let id = try await library.addDocument()
    _ = try await library.services().filer
        .move(id, to: ring.folders[0].id, subfolder: nil, name: "new.pdf", kind: .filing, trigger: .user)
    #expect(library.paths().contains("A/1/new.pdf"))
}

/// All of them get their old paths, or none.
@Test func correctsSwappedFoldersInOneStep() async throws {
    var calls = 0, seen: Set<[String]> = []
    while true {
        let ring = try await Ring(count: 2), library = ring.library
        let store = try library.restartedStore(), power = Power(calls: calls)
        _ = try? await library.services(
            files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: store, power: power)
        ).recovery.run()
        seen.insert(try library.store.folders().filter { folder in ring.folders.contains { $0.id == folder.id } }.map(\.path))
        _ = try await library.services(store: store).recovery.run()
        try ring.expectCorrected("\(calls) calls")
        if power.isOn { break }
        calls += 1
    }
    // Before anything, after the folder around them, and after both.
    #expect(seen == [["C/2", "C/1"], ["A/2", "A/1"], ["A/1", "A/2"]])
}

enum Occupant: CaseIterable, Sendable { case withoutID, gone, elsewhere, inactive, inactiveElsewhere, sameID }

/// `A` is at its old place, but by now the index has another folder there. The directory has the ID
/// of `A`, so the other one is somewhere else or gone.
@Test(arguments: Occupant.allCases) func givesAFolderItsPlaceBack(occupant: Occupant) async throws {
    let library = try TestLibrary(), filer = library.services().filer
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed)
    _ = try await filer.renameFolder(nested.id, to: "M")
    _ = try await filer.renameFolder(library.a.id, to: "C")
    let renames = try library.store.entries(after: 0)
    try library.moveByHand("C/M", to: "C/N")
    try library.moveByHand("C", to: "A")
    try library.addFolder("B/other")
    let fileID: UInt64? = switch occupant {
    case .withoutID: nil
    case .gone, .inactive: 4711
    case .elsewhere, .inactiveElsewhere: try library.files.entry(at: library.url.appending(path: "B/other"))?.fileID
    case .sameID: renames[0].fileID
    }
    // One with only a different case, and one that would be in it.
    let isInactive = [.inactive, .inactiveElsewhere].contains(occupant)
    let other = Folder(
        id: FolderID(), path: "a", fileID: fileID, details: "", subfolderPerYear: false, isActive: !isInactive)
    let inside = Folder(id: FolderID(), path: "a/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(other)
    try library.store.save(inside)
    let store = try library.restartedStore(), services = library.services(store: store), paths = library.paths()

    let outcomes = try await services.recovery.run()

    let leaves = [RecoveryOutcome.folderNotFound(other.id, path: "a"), .folderNotFound(inside.id, path: "a/N")]
    #expect(outcomes.filter { !leaves.contains($0) } == renames.map { .foundAtOldPlace($0.id) })
    #expect(outcomes.contains(leaves[0]) == [.withoutID, .gone].contains(occupant) && outcomes.contains(leaves[1]))
    let folders = try store.folders()
    // The same directory in the list twice has one path.
    let otherPath = switch occupant {
    case .elsewhere, .inactiveElsewhere: "B/other"
    case .sameID: "A"
    case .withoutID, .gone, .inactive: ""
    }
    #expect(folders.map(\.path) == ["A", "B", "A/N", otherPath, ""])
    #expect(folders.map(\.isActive) == [true, true, true, [.elsewhere, .sameID].contains(occupant), false])
    // Only what the app lost can be located again, not what the user had removed.
    #expect(folders.map(\.lostPath) == [nil, nil, nil, [.withoutID, .gone].contains(occupant) ? "a" : nil, "a/N"])
    try library.expectConsistentIndex(store, [id], folders: folders.filter(\.isActive))
    #expect(library.paths() == paths)
    #expect(try await services.recovery.run() == [] && library.restartedStore().entriesToCheck().isEmpty)
    // Nothing goes into the wrong directory.
    let new = try await library.addDocument()
    await #expect(throws: FilingError.folderMissing(inside.id)) {
        try await services.filer.move(new, to: inside.id, subfolder: nil, name: "y.pdf", kind: .filing, trigger: .user)
    }
    #expect(try await services.filer.renameFolder(library.a.id, to: "Q").path == "Q")
}

/// The user took a folder out of the list and added its directory again. Both have always had the
/// same path, and the documents of the first one are still found through it.
@Test func keepsAFormerFolderTogetherWithItsSuccessor() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    var former = library.a
    former.isActive = false
    try library.store.save(former)
    let new = Folder(id: FolderID(), path: "A", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(new)
    _ = try await library.services().filer.renameFolder(new.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    try library.moveByHand("C", to: "A")
    #expect(try await library.services(store: library.restartedStore()).recovery.run() == [.foundAtOldPlace(rename.id)])
    #expect(try library.store.folders().map(\.path) == ["A", "B", "A"])
    try library.expectConsistentIndex(library.store, [id])
}

/// Nobody can say where the other folder is, so nothing changes until that is clear.
@Test func waitsIfTheOtherFolderCannotBeFound() async throws {
    let library = try TestLibrary()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    try library.moveByHand("C", to: "A")
    let other = Folder(id: FolderID(), path: "A", fileID: 4711, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(other)
    let folders = try library.store.folders(), store = try library.restartedStore(), services = library.services(store: store)
    try await library.withoutAccess(to: "B") { () async throws in
        #expect(try await services.recovery.run() == [])
        #expect(try store.folders() == folders && store.entriesToCheck() == [rename])
    }
    #expect(try await services.recovery.run() == [.foundAtOldPlace(rename.id), .folderNotFound(other.id, path: "A")])
}

/// The folder inside comes back with the one around it, to a path that another one has.
@Test(arguments: [false, true]) func neverGivesTwoFoldersOnePath(isReallyThere: Bool) async throws {
    let library = try TestLibrary()
    try library.addFolder("A/N")
    let item = try library.files.entry(at: library.url.appending(path: "A/N"))
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    let other = Folder(
        id: FolderID(), path: "A/N", fileID: isReallyThere ? item?.fileID : 4711, details: "", subfolderPerYear: false,
        isActive: true)
    try library.store.save(other)
    try library.moveByHand("C", to: "A")
    let loser = isReallyThere ? nested : other
    #expect(try await library.services(store: library.restartedStore()).recovery.run()
        == [.foundAtOldPlace(rename.id), .folderNotFound(loser.id, path: isReallyThere ? "C/N" : "A/N")])
    #expect(try library.store.folders().map(\.path) == ["A", "B"] + (isReallyThere ? ["", "A/N"] : ["A/N", ""]))
}

/// The other folder has an interrupted rename, which says where it is.
@Test func settlesTheRenameOfTheOtherFolderFirst() async throws {
    let library = try TestLibrary()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "T")
    let lost = try #require(try library.store.entries(after: 0).first)
    let item = try #require(try library.files.entry(at: library.url.appending(path: "B")))
    var other = library.b
    other.path = "A"
    try library.store.save(other)
    let open = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: other.id,
        source: .library(path: "A"), target: .library(path: "D"), fileID: item.fileID, size: 0, sha256: nil, undoes: nil,
        state: .planned, createdAt: Date(), finishedAt: nil))
    try library.moveByHand("B", to: "D")
    try library.moveByHand("T", to: "A")
    #expect(try await library.services(store: library.restartedStore()).recovery.run()
        == [.completed(open.id), .foundAtOldPlace(lost.id)])
    #expect(try library.store.folders().map(\.path) == ["A", "D"])
    #expect(try library.store.folders().allSatisfy(\.isActive))
}

/// Two folders were swapped in Finder, so each path in the index leads to the other directory.
@Test(arguments: [false, true]) func neverFilesIntoTheFolderOfAnotherOne(isKnown: Bool) async throws {
    let library = try TestLibrary(), filer = library.services().filer, id = try await library.addDocument()
    var a = library.a, b = library.b
    a.fileID = isKnown ? try library.files.entry(at: library.url.appending(path: "B"))?.fileID : nil
    b.fileID = try library.files.entry(at: library.url.appending(path: "A"))?.fileID
    for folder in [a, b] { try library.store.save(folder) }
    await #expect(throws: FilingError.folderMissing(a.id)) {
        try await filer.move(id, to: a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    }
    await #expect(throws: FilingError.folderMissing(a.id)) { try await filer.renameFolder(a.id, to: "D") }
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    #expect(try library.store.entries(after: 0).isEmpty)
    // The user took `b` out of the list and added its directory again.
    b.isActive = false
    try library.store.save(b)
    if !isKnown {
        _ = try await filer.move(id, to: a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
        #expect(library.paths() == ["A/x.pdf"])
    }
}

/// On most Macs, the folder inside is found under both names of the one around it.
@Test func findsAFolderInsideALostChangeOfCase() async throws {
    let library = try TestLibrary(), filer = library.services().filer
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed)
    _ = try await filer.renameFolder(library.a.id, to: "a")
    _ = try await filer.renameFolder(nested.id, to: "M")
    try library.moveByHand("a/M", to: "a/N")
    try library.moveByHand("a", to: "A")
    #expect(try await library.services(store: library.restartedStore()).recovery.run().count == 2)
    #expect(try library.store.folders().map(\.path) == ["A", "B", "A/N"])
    #expect(library.paths() == ["A/N/x.pdf"])
    try library.expectConsistentIndex(library.store, [id])
}

/// The app or the user made another folder with the new name.
@Test func findsAFolderAlthoughItsNewNameIsTaken() async throws {
    let filed = try await Filed(), library = filed.library
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    try library.moveByHand("C", to: "A")
    try library.addFolder("C")
    #expect(try await filed.recover() == [.foundAtOldPlace(rename.id)])
    #expect(try library.store.folders().map(\.path) == ["A", "B"])
    try library.expectConsistentIndex(library.store, [filed.id])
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

/// The folder has a wrong path in the index, so the file of the interrupted move seems to be gone.
@Test(arguments: [JournalEntry.Kind.filing, .correction, .undo], [false, true])
func waitsWithAnInterruptedMoveInAnUncheckedFolder(kind: JournalEntry.Kind, hasMoved: Bool) async throws {
    let library = try TestLibrary(), filer = library.services().filer
    let id = try await library.addDocument(at: .folder(library.b.id, path: "x.pdf"), state: .filed)
    let before = library.checksums()
    _ = try await filer.renameFolder(library.b.id, to: "C")
    let rename = try #require(try library.store.entries(after: 0).first)
    let entry = try library.plan(id, to: .folder(library.b.id, path: "y.pdf"), kind: kind)
    try library.moveByHand("C", to: "B")
    if hasMoved { try library.moveByHand("B/x.pdf", to: "B/y.pdf") }
    let document = try library.store.document(id), store = try library.restartedStore(), paths = library.paths()

    let refusing = PoweredStore(base: store, power: Power(), refusedState: .notMoved)
    let error = await #expect(throws: RecoveryInterrupted.self) { try await library.services(store: refusing).recovery.run() }
    #expect(error?.outcomes == [])
    #expect(try store.plannedEntries() == [entry] && store.entriesToCheck() == [rename])
    #expect(try library.store.document(id) == document && library.paths() == paths)

    let outcome = hasMoved ? RecoveryOutcome.completed(entry.id) : kind == .filing ? .repeated(entry.id) : .leftInPlace(entry.id)
    #expect(try await library.services(store: store).recovery.run() == [.foundAtOldPlace(rename.id), outcome])
    #expect(library.paths() == [hasMoved || kind == .filing ? "B/y.pdf" : "B/x.pdf"])
    #expect(try library.store.document(id)?.state == .filed)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// A move that the user confirmed is not repeated into a folder whose place is unclear. If the
/// document is gone, a file in that folder is not offered as the replaced one either.
@Test(arguments: [false, true]) func waitsWithAMoveIntoAnUncheckedFolder(isGone: Bool) async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.moveByHand("C", to: "A")
    // Something else has the new name.
    try library.addFolder("C")
    if isGone {
        try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
        try library.addFile("C/Name.pdf", "a stranger's file")
    }
    let paths = library.paths(), store = try library.restartedStore(), refusing = PoweredStore(base: store, power: Power(), refusedState: .notMoved)
    await #expect(throws: RecoveryInterrupted.self) { try await library.services(store: refusing).recovery.run() }
    #expect(try store.plannedEntries() == [entry] && library.paths() == paths)
    let outcome = try #require(try await library.services(store: store).recovery.run().last)
    if isGone {
        guard case .neitherFound(entry.id, _, _) = outcome else { Issue.record("\(outcome)"); return }
        #expect(library.paths() == paths)
        return
    }
    #expect(outcome == .repeated(entry.id))
    #expect(library.paths() == ["A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
}

/// A folder that has nothing to do with it cannot be checked.
@Test(arguments: [false, true]) func neverWaitsForAnUnrelatedFolder(isRename: Bool) async throws {
    let library = try TestLibrary(), filer = library.services().filer
    try library.addFolder("B/N")
    let nested = Folder(id: FolderID(), path: "B/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    _ = try await filer.renameFolder(nested.id, to: "M")
    let id = try await library.addDocument(), store = try library.restartedStore(), notes = try store.entriesToCheck()
    library.files.state.withLock { _ = $0.unreadable.insert("M") }
    let services = library.services(store: store)
    if isRename {
        let item = try #require(try library.files.entry(at: library.url.appending(path: "A")))
        let entry = try store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
            source: .library(path: "A"), target: .library(path: "C"), fileID: item.fileID, size: 0, sha256: nil, undoes: nil,
            state: .planned, createdAt: Date(), finishedAt: nil))
        try FileManager.default.removeItem(at: library.url.appending(path: "A"))
        guard case .neitherFound(entry.id, _, _) = try #require(try await services.recovery.run().first)
        else { Issue.record(); return }
    } else {
        let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
        #expect(try await services.recovery.run() == [.repeated(entry.id)])
        #expect(library.paths() == ["A/Name.pdf"])
    }
    #expect(try store.plannedEntries().isEmpty && Set(notes.map(\.id)).isSubset(of: store.entriesToCheck().map(\.id)))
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

/// The folder is in another one whose rename was lost. The journal has the path from before.
@Test(arguments: [false, true], [false, true])
func settlesAnInterruptedRenameInAFolderThatWasFound(hasMoved: Bool, isRefusedFirst: Bool) async throws {
    let filed = try await Filed(), library = filed.library
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed), before = library.checksums()
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    let lost = try #require(try library.store.entries(after: 0).first)
    let item = try #require(try library.files.entry(at: library.url.appending(path: "C/N")))
    let open = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: nested.id,
        source: .library(path: "C/N"), target: .library(path: "C/M"), fileID: item.fileID, size: 0, sha256: nil, undoes: nil,
        state: .planned, createdAt: Date(), finishedAt: nil))
    if hasMoved { try library.moveByHand("C/N", to: "C/M") }
    try library.moveByHand("C", to: "A")
    let store = try library.restartedStore()
    if isRefusedFirst {
        let refusing = PoweredStore(base: store, power: Power(), refusedState: .notMoved)
        await #expect(throws: RecoveryInterrupted.self) { try await library.services(store: refusing).recovery.run() }
        #expect(try store.plannedEntries() == [open])
        #expect(try store.entriesToCheck().contains(lost))
    }

    #expect(try await filed.recover(store) == [.foundAtOldPlace(lost.id), hasMoved ? .completed(open.id) : .repeated(open.id)])

    #expect(try library.store.folders().map(\.path) == ["A", "B", "A/M"])
    #expect(library.paths() == ["A/Name.pdf", "A/M/x.pdf"])
    try library.expectConsistentIndex(library.store, [filed.id, id])
    #expect(library.checksums() == before)
}

/// The other way round: until the interrupted rename is settled, nobody knows where the lost one was.
@Test func findsAFolderInsideAnInterruptedRename() async throws {
    let library = try TestLibrary()
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed)
    _ = try await library.services().filer.renameFolder(nested.id, to: "M")
    let lost = try #require(try library.store.entries(after: 0).first)
    let item = try #require(try library.files.entry(at: library.url.appending(path: "A")))
    let open = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "A"), target: .library(path: "C"), fileID: item.fileID, size: 0, sha256: nil, undoes: nil,
        state: .planned, createdAt: Date(), finishedAt: nil))
    try library.moveByHand("A/M", to: "A/N")
    try library.moveByHand("A", to: "C")
    let outcomes = try await library.services(store: library.restartedStore()).recovery.run()
    #expect(outcomes == [.completed(open.id), .foundAtOldPlace(lost.id)])
    #expect(try library.store.folders().map(\.path) == ["C", "B", "C/N"])
    try library.expectConsistentIndex(library.store, [id])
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

// MARK: Many moves

/// Writing to the disk and reading whole folders take time, so neither happens once for each document.
@Test(arguments: [false, true]) func checksManyMovesInOneStep(areDeleted: Bool) async throws {
    func calls(count: Int) async throws -> (writes: Int, reads: Int) {
        let library = try TestLibrary(), filer = library.services().filer
        for number in 1...count {
            let id = try await library.addDocument(at: .inbox(name: "\(number).pdf"))
            _ = try await filer.move(
                id, to: library.a.id, subfolder: nil, name: "\(number).pdf", kind: .filing, trigger: .user)
            if areDeleted { try FileManager.default.removeItem(at: library.url.appending(path: "A/\(number).pdf")) }
        }
        let store = try library.restartedStore(), power = Power()
        let outcomes = try await library.services(
            files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: store, power: power)
        ).recovery.run()
        #expect(try outcomes.isEmpty && store.entriesToCheck().isEmpty)
        let calls = power.calls
        return (calls.count { $0.hasPrefix("finish") }, calls.count { $0.hasPrefix("list") })
    }
    let few = try await calls(count: 2), many = try await calls(count: 9)
    #expect(few == many && many.writes == 1)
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
