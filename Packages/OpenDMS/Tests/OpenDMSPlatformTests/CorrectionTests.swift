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
    try await desk.fileAlone(id)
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
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.fileAlone(id)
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

/// The index has the old path of the folder until somebody looks for it.
@Test(arguments: [true, false]) func followsAFolderThatWasRenamedInFinder(onlyTags: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    _ = try await desk.folders.refresh()
    try await desk.fileAlone(id)
    try library.moveByHand("A", to: "Z")
    let new = onlyTags ? letterMetadata(tags: ["neu"]) : letterMetadata(title: "x")
    let corrected = try await desk.correct(id, new)
    #expect(corrected.folderID == library.a.id && corrected.metadata == new)
    #expect(library.paths() == ["Z/\(onlyTags ? letterName : "2026-03-14 Musterhaus Versicherung AG – x.pdf")"])
    // Nobody has said that the folder is right if only the tags are new.
    #expect(try desk.store.decisions().count == (onlyTags ? 0 : 1))
    try library.expectConsistentIndex(library.store, [id])
}

/// However the folder is named in the decision.
@Test func tagsAloneAreNeverADecision() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.fileAlone(id)
    let tags = letterMetadata(tags: ["neu"])
    let corrected = try await desk.review.correct(id, Confirmation(folder: .new(name: "A"), metadata: tags))
    #expect(corrected.metadata == tags && corrected.folderID == desk.library.a.id)
    #expect(try desk.store.decisions().isEmpty && desk.store.journal(for: id).count == 1)
}

// MARK: Names and numbers

/// The number is a part of the title here, and not there because the name was taken.
@Test func changesANumberInTheTitle() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.confirm(id, letterMetadata(title: "Rechnung (2)"))
    let name = "2026-03-14 Musterhaus Versicherung AG – Rechnung.pdf"
    #expect(try desk.review.proposedName(for: id, metadata: letterMetadata(title: "Rechnung")) == name)
    #expect(try await desk.correct(id, letterMetadata(title: "Rechnung")).location == .folder(desk.library.a.id, path: name))
}

/// It was filed before, and the failure has only put it into review.
@Test func repeatsAFailedCorrection() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan(), filed = try await desk.confirm(id)
    desk.library.files.failNextMoves(.noSpace)
    await #expect(throws: FilingError.store(.noSpace)) { try await desk.correct(id, in: desk.library.b) }
    #expect(try desk.document(id).state == .review)
    let corrected = try await desk.correct(id, in: desk.library.b)
    #expect(corrected.filedAt == filed.filedAt && corrected.state == .filed)
    #expect(try desk.store.journal(for: id).map(\.kind) == [.correction, .correction, .filing])
}

// MARK: Taken back

private let addendum = letterMetadata(sender: "Nordlicht", type: "Brief", date: "2026-05-05", year: 2026, title: "Nachtrag")
private let addendumName = "2026-05-05 Nordlicht – Nachtrag.pdf"

/// Name and metadata go together, so the same correction works again.
@Test(arguments: [false, true]) func undoBringsBackTheMetadata(isInterrupted: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try await desk.correct(id, addendum)
    var tagged = addendum
    tagged.tags = ["neu"]
    try await desk.correct(id, tagged)
    if isInterrupted {
        let power = Power(), files = HookedFiles(library.files, after: { if $0.name == .move { power.cut() } })
        let store = PoweredStore(base: library.store, power: power)
        _ = try? await ReviewDesk(library, files: files, store: store).undoNewest(id)
        #expect(try library.store.plannedEntries().count == 1)
        _ = try await library.services().recovery.run()
    } else {
        _ = try await desk.undoNewest(id)
    }
    // The tags are in no name, and the user can have changed them since.
    #expect(try desk.document(id).metadata == letterMetadata(tags: ["neu"]))
    #expect(try desk.document(id).location == .folder(library.a.id, path: letterName))
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Beitragsrechnung"])
    #expect(try await desk.store.search("Nordlicht", limit: 9).isEmpty)

    let again = try await desk.correct(id, addendum)
    #expect(again.location == .folder(library.a.id, path: addendumName) && again.metadata == addendum)
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Nachtrag"])
}

/// In the inbox, what the user has typed is the better suggestion.
@Test func undoOfTheFilingKeepsWhatTheUserSaid() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.confirm(id, addendum)
    let returned = try await desk.undoNewest(id)
    #expect(returned.location.isInInbox && returned.metadata == addendum)
}

/// After a power failure, the file is where it was before the last move, or before the undo of it.
@Test(arguments: [false, true]) func aLostMoveBringsBackTheMetadata(isUndo: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try await desk.confirm(id)
    try await desk.correct(id, addendum)
    if isUndo { _ = try await desk.undoNewest(id) }
    let (new, old) = isUndo ? (letterName, addendumName) : (addendumName, letterName)
    try library.moveByHand("A/\(new)", to: "A/\(old)")
    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    let found = try desk.document(id)
    #expect(found.state == .review && found.reasons == [.foundAtOldPlace])
    var expected = isUndo ? addendum : letterMetadata()
    expected.tags = ["Beitrag"]
    #expect(found.metadata == expected && found.location == .folder(library.a.id, path: old))
    // The user simply says it again.
    let (wanted, name) = isUndo ? (letterMetadata(), letterName) : (addendum, addendumName)
    #expect(try await desk.confirm(id, wanted).location == .folder(library.a.id, path: name))
    #expect(try desk.store.confirmedFilings().map(\.title) == [wanted.title])
}

/// The change of the type was about the withdrawn correction. What the user said before it counts again,
/// whether the correction went to another folder or only changed the name.
@Test(arguments: [false, true]) func undoBelowAChangeWithoutAMoveBringsBackTheDecision(otherFolder: Bool) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan(), folder = otherFolder ? desk.library.b : desk.library.a
    try await desk.confirm(id)
    try await desk.correct(id, in: folder, letterMetadata(sender: "Nordlicht"))
    try await desk.correct(id, in: folder, letterMetadata(sender: "Nordlicht", type: "Brief"))
    try await desk.correct(id, in: folder, letterMetadata(sender: "Nordlicht", type: "Bescheid"))
    #expect(try desk.store.confirmedFilings().map(\.documentType) == ["Bescheid"])
    let undone = try await desk.undoNewest(id)
    #expect(undone.folderID == desk.library.a.id && undone.metadata == letterMetadata())
    let counting = try desk.store.confirmedFilings()
    #expect(counting.map(\.sender) == [letterMetadata().sender] && counting.map(\.documentType) == ["Rechnung"])
    #expect(try desk.store.decisions().map(\.isActive) == [true, false, false, false])
    // What the user says from now on counts as always.
    try await desk.correct(id, letterMetadata(type: "Mahnung"))
    #expect(try desk.store.confirmedFilings().map(\.documentType) == ["Mahnung"])
    _ = try await desk.undoNewest(id)
    #expect(try desk.store.confirmedFilings().isEmpty)
}

/// For example one that the user had moved into the library without the app.
@Test(arguments: [[], ["neu"]]) func undoBringsBackThatNothingWasKnown(tags: [String]) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try await desk.fileAlone(id)
    try desk.change(id) { $0.metadata = nil }
    let wanted = letterMetadata(sender: "Nordlicht", tags: tags), corrected = try await desk.correct(id, wanted)
    let metadata = try await desk.undoNewest(id).metadata
    #expect(metadata?.sender == nil && metadata?.date == nil && (metadata?.title ?? "").isEmpty)
    #expect(metadata?.tags ?? [] == tags)
    #expect(try await desk.correct(id, wanted).location == corrected.location)
}

/// Nobody can say which of the two is meant, so the document must not leave its folder in the index.
@Test func asksIfAFolderWasRenamedAndMadeAgain() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    _ = try await desk.folders.refresh()
    try await desk.confirm(id)
    try library.moveByHand("A", to: "Z")
    try library.addFolder("A")
    let before = try desk.document(id)
    for metadata in [letterMetadata(tags: ["neu"]), letterMetadata(title: "x")] {
        try await desk.expectNoMove(FilingError.folderNotConfirmed(library.a.id)) { try await desk.correct(id, metadata) }
        #expect(try desk.document(id) == before)
    }
    _ = try await desk.folders.relocate(library.a.id, to: library.url.appending(path: "Z"))
    #expect(try await desk.correct(id, letterMetadata(title: "x")).folderID == library.a.id)
    #expect(library.paths() == ["Z/2026-03-14 Musterhaus Versicherung AG – x.pdf"])
}

/// The download settles it, and there is nothing that the user could decide.
@Test func waitsForAFolderAroundTheOneOfTheDocument() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try library.addFolder("Around")
    try library.addFolder("Around/Inner")
    let inner = Folder(id: FolderID(), path: "Around/Inner", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try desk.store.save(inner)
    _ = try await desk.folders.refresh()
    try await desk.confirm(id, in: inner)
    try library.files.makePlaceholder(library.url.appending(path: "Around"))
    let before = try desk.document(id)
    for metadata in [letterMetadata(tags: ["neu"]), letterMetadata(title: "x")] {
        try await desk.expectNoMove(FilingError.store(.notLocal)) { try await desk.correct(id, in: inner, metadata) }
        #expect(try desk.document(id) == before)
    }
    #expect(library.files.state.withLock { $0.downloads.contains { $0.lastPathComponent == "Around" } })
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await desk.correct(id, in: inner, letterMetadata(title: "x")).folderID == inner.id)
}

/// The type was about the document after the lost move, so it ends together with it.
@Test func aDecisionEndsWithTheLostMoveBeforeIt() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan(), other = try await desk.scan("2.pdf", 2)
    try await desk.confirm(id)
    try await desk.correct(id, addendum)
    var typed = addendum
    typed.documentType = "Bescheid"
    try await desk.correct(id, typed)
    // Nothing of this was lost.
    try await desk.confirm(other, letterMetadata(title: "Andere"))
    try library.moveByHand("A/\(addendumName)", to: "A/\(letterName)")
    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    try await desk.correct(id, letterMetadata(title: "Vierter"))
    #expect(Set(try desk.store.confirmedFilings().map(\.title)) == ["Vierter", "Andere"])
    let undone = try await desk.undoNewest(id)
    #expect(undone.state == .filed && undone.metadata == letterMetadata())
    // As after every correction that failed: the user thinks that the first one is wrong.
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Andere"])
}
