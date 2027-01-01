import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

// Corrections of documents that are filed already.

@Test func movesACorrectedDocumentAndLearnsFromIt() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan(), before = library.checksums()
    try await desk.confirm(id)
    let new = letterMetadata(title: "Nachtrag")
    let corrected = try await desk.correct(id, in: library.b, new)
    #expect(corrected.location == .folder(library.b.id, path: letterName.replacing("Beitragsrechnung", with: "Nachtrag")))
    #expect(corrected.metadata == new && corrected.folderID == library.b.id)
    #expect(try desk.store.journal(for: id).map(\.kind) == [.correction, .filing])
    let examples = try ExampleFinder(store: desk.store).examples(sender: new.sender, text: "")
    #expect(examples == [FilingExample(sender: new.sender!, documentType: "Rechnung", title: "Nachtrag", folder: "B")])
    try library.expectConsistentIndex(library.store, [id])

    // Once more, and everything back.
    try await desk.correct(id, letterMetadata(title: "Dritter"))
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Dritter"])
    for titles in [["Nachtrag"], ["Beitragsrechnung"], []] {
        _ = try await desk.undoNewest(id)
        #expect(try desk.store.confirmedFilings().map(\.title) == titles)
    }
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"] && library.checksums() == before)
}

/// Also if its content is only in iCloud. And nobody has said that the folder is right.
@Test func movesNothingIfOnlyTheTagsChange() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    _ = try await desk.parts.filer.move(
        id, to: library.a.id, subfolder: nil, name: letterName, kind: .filing, trigger: .automatic)
    try library.files.makePlaceholder(library.url.appending(path: "A/\(letterName)"))
    let journal = try desk.store.journal(for: id), paths = library.paths()
    let corrected = try await desk.correct(id, letterMetadata(tags: ["eins", "zwei"]))
    #expect(corrected.metadata?.tags == ["eins", "zwei"] && corrected.state == .filed)
    #expect(try desk.store.journal(for: id) == journal && library.paths() == paths && desk.store.decisions().isEmpty)
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
    #expect(try await desk.store.search("zwei", limit: 9).map(\.documentID) == [id])
}

/// The type is not in the name, so there is nothing to move. But it is a decision.
@Test func countsACorrectionWithoutAMove() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    _ = try await desk.parts.filer.move(
        id, to: library.a.id, subfolder: nil, name: letterName, kind: .filing, trigger: .automatic)
    try await desk.correct(id, letterMetadata(type: "Bescheid"))
    #expect(try desk.store.journal(for: id).count == 1 && desk.document(id).metadata?.documentType == "Bescheid")
    #expect(try desk.store.confirmedFilings().map(\.documentType) == ["Bescheid"])
}

@Test func renamesInTheSameFolder() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    // The user has sorted the folder.
    try library.addFolder("A/Haus")
    try library.moveByHand("A/\(letterName)", to: "A/Haus/\(letterName)")
    let corrected = try await desk.correct(id, letterMetadata(sender: "Nordlicht"))
    #expect(corrected.location == .folder(library.a.id, path: "Haus/2026-03-14 Nordlicht – Beitragsrechnung.pdf"))
    #expect(try desk.store.journal(for: id).first?.kind == .correction)
    #expect(try desk.store.confirmedFilings().map(\.sender) == ["Nordlicht"])
    try library.expectConsistentIndex(library.store, [id])
}

@Test func changesTheYearOnlyIfTheUserDoes() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    var folder = desk.library.a
    folder.subfolderPerYear = true
    try desk.store.save(folder)
    try await desk.confirm(id)
    #expect(try await desk.correct(id, letterMetadata(year: 2024)).location == .folder(folder.id, path: "2024/\(letterName)"))
    #expect(try await desk.correct(id, letterMetadata(year: nil)).location == .folder(folder.id, path: letterName))
}

/// The name stays as long as what the user changes is not in it.
@Test func keepsANameThatTheUserHasGiven() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try library.moveByHand("A/\(letterName)", to: "A/my name.pdf")
    #expect(try await desk.correct(id, letterMetadata(type: "Brief")).location == .folder(library.a.id, path: "my name.pdf"))
    #expect(try desk.review.proposedName(for: id, metadata: letterMetadata()) == "my name.pdf")
    #expect(try await desk.correct(id, in: library.b, letterMetadata(type: "Brief")).location == .folder(library.b.id, path: "my name.pdf"))
    #expect(try await desk.correct(id, in: library.b, letterMetadata(title: "x")).location
        == .folder(library.b.id, path: "2026-03-14 Musterhaus Versicherung AG – x.pdf"))
}

/// `Name (2)` is the right name while `Name` is taken, and no reason for `Name (3)`.
@Test func keepsTheNumberOfATakenName() async throws {
    let desk = try ReviewDesk(), library = desk.library, ids = [try await desk.scan("1.pdf", 1), try await desk.scan("2.pdf", 2)]
    for id in ids { try await desk.confirm(id) }
    let numbered = FileNamer.withSuffix(letterName, 2)
    #expect(try await desk.correct(ids[1], letterMetadata(type: "Brief")).location == .folder(library.a.id, path: numbered))
    #expect(try await desk.correct(ids[1], in: library.b, letterMetadata(type: "Brief")).location == .folder(library.b.id, path: letterName))
}

// MARK: What counts

enum FailedMove: CaseIterable, Sendable { case noSpace, folderMissing, onlyInICloud }

/// What the user said counts for filing alone only after the file is where it belongs. Also if only its
/// name was wrong, so that the folder says nothing about it.
@Test(arguments: [(FailedMove.noSpace, true), (.noSpace, false), (.onlyInICloud, true), (.onlyInICloud, false), (.folderMissing, true)])
func countsACorrectionOnlyAfterItsMove(failure: FailedMove, otherFolder: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, folder = otherFolder ? library.b : library.a
    let id = try await desk.scan(), new = letterMetadata(sender: "Nordlicht"), away = library.root.appending(path: "away")
    try await desk.confirm(id)
    let before = try desk.document(id), folderURL = library.url.appending(path: folder.path)
    switch failure {
    case .noSpace: library.files.failNextMoves(.noSpace)
    case .onlyInICloud: library.files.failNextMoves(.notLocal)
    // Nothing about this gets into the journal.
    case .folderMissing: try FileManager.default.moveItem(at: folderURL, to: away)
    }
    await #expect(throws: FilingError.self) { try await desk.correct(id, in: folder, new) }
    #expect(try desk.store.confirmedFilings().isEmpty)
    #expect(try desk.document(id).metadata == before.metadata && desk.document(id).location == before.location)

    if failure == .folderMissing { try FileManager.default.moveItem(at: away, to: folderURL) }
    let corrected = try await desk.correct(id, in: folder, new)
    #expect(corrected.location == .folder(folder.id, path: "2026-03-14 Nordlicht – Beitragsrechnung.pdf"))
    #expect(corrected.metadata == new && corrected.reasons.isEmpty)
    #expect(try desk.store.confirmedFilings().map(\.sender) == ["Nordlicht"])
}

/// Two decisions are needed before the app files a kind of document alone.
@Test func aSecondCorrectionReplacesTheFirst() async throws {
    let desk = try ReviewDesk(), a = desk.library.a, b = desk.library.b
    func mayFileAlone(_ folder: Folder) throws -> Bool {
        let folders = try desk.store.confirmedFilings().folders(sender: letterMetadata().sender!, type: "Rechnung")
        return AutomaticFiling.isConfirmed(folder.id, by: folders)
    }
    let ids = [try await desk.scan("1.pdf", 1), try await desk.scan("2.pdf", 2)]
    for id in ids { try await desk.confirm(id) }
    #expect(try mayFileAlone(a))
    try await desk.correct(ids[1], in: b)
    #expect(try !mayFileAlone(a) && !mayFileAlone(b))
    desk.library.files.failNextMoves(.noSpace)
    await #expect(throws: FilingError.store(.noSpace)) { try await desk.correct(ids[0], in: b) }
    #expect(try !mayFileAlone(a) && !mayFileAlone(b))
    try await desk.correct(ids[0], in: b)
    #expect(try mayFileAlone(b))
}

// MARK: Files moved by hand

@Test func neverMovesAFileBackThatTheUserHasMoved() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try library.moveByHand("A/\(letterName)", to: "B/x.pdf")
    // The user still sees the old folder and only changes the tags.
    try await desk.expectNoMove(ReviewError.movedByHand) { try await desk.correct(id, letterMetadata(tags: [])) }
    #expect(try desk.document(id).location == .folder(library.b.id, path: "x.pdf") && desk.document(id).folderID == library.b.id)
    #expect(try await desk.correct(id).location == .folder(library.a.id, path: "x.pdf"))
}

@Test func filesADocumentThatWasPutBackByHand() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try library.moveByHand("A/\(letterName)", to: "_Inbox/back.pdf")
    try await desk.expectNoMove(ReviewError.movedByHand) { try await desk.correct(id, letterMetadata(tags: [])) }
    #expect(try desk.document(id).state == .review && desk.document(id).reasons == [.returnedByUndo])
    #expect(try await desk.correct(id, in: library.b).location == .folder(library.b.id, path: letterName))
    #expect(try desk.store.journal(for: id).first?.source == .inbox(name: "back.pdf"))
}

/// For example on a disk that was not connected when the app looked for it.
@Test func correctsADocumentThatIsBack() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try desk.change(id) { $0.state = .missing }
    let corrected = try await desk.correct(id, in: library.b)
    #expect(corrected.state == .filed && corrected.location == .folder(library.b.id, path: letterName))
    #expect(try desk.store.journal(for: id).first?.kind == .correction)
}

@Test func movesNothingIfAFiledDocumentIsDeleted() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.confirm(id)
    try FileManager.default.removeItem(at: desk.library.url.appending(path: "A/\(letterName)"))
    try await desk.expectNoMove(FilingError.sourceMissing) { try await desk.correct(id, in: desk.library.b) }
    #expect(try desk.document(id).state == .missing)
}

/// In the library, the user may edit a document.
@Test(arguments: [false, true]) func correctsADocumentThatWasEdited(atomically: Bool) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.confirm(id)
    try desk.library.edit("A/\(letterName)", atomically: atomically)
    #expect(try await desk.correct(id, in: desk.library.b).state == .filed)
    try desk.library.expectConsistentIndex(desk.store, [id])
}
