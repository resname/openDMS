import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

// The app cannot tell whose file is in the place of a document, and the user says: this is the right one.

extension ReviewDesk {
    /// `x.pdf` in A and `y.pdf` in B, filed by the app and with their texts.
    fileprivate func twoFiled() async throws -> (x: DocumentID, y: DocumentID) {
        var ids: [DocumentID] = []
        for (name, folder) in [("x.pdf", library.a), ("y.pdf", library.b)] {
            let id = try await library.addDocument(at: .inbox(name: name), content: letter(ids.count + 1))
            try change(id) { $0.metadata = letterMetadata() }
            try store.saveText([PageText(page: 1, text: letter(ids.count + 1), source: .ocr)], for: id)
            _ = try await parts.filer.move(id, to: folder.id, subfolder: nil, name: name, kind: .filing, trigger: .user)
            ids.append(id)
        }
        return (ids[0], ids[1])
    }

    private func file(_ path: String) -> URL { library.url.appending(path: path) }

    /// As in Finder: the other file goes, and a new one is in its place.
    fileprivate func copy(_ path: String, over other: String) throws {
        try? FileManager.default.removeItem(at: file(other))
        try FileManager.default.copyItem(at: file(path), to: file(other))
    }

    /// Refused without any effect, also on the documents.
    fileprivate func expectRefusal(
        _ error: some Error & Equatable, of shown: FileInPlace, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let all = Set(DocumentState.allCases), before = try store.documents(in: all)
        try await expectNoMove(error, sourceLocation: sourceLocation) { _ = try await review.useFile(shown) }
        #expect(try store.documents(in: all) == before, sourceLocation: sourceLocation)
    }
}

@Test func theUserSaysWhichFileIsTheRightOne() async throws {
    let desk = try ReviewDesk(), library = desk.library, store = desk.store, (x, y) = try await desk.twoFiled()
    let filing = try #require(try desk.undo.undoableEntry(for: x)), before = try desk.document(x)
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    // However often the app looks, it cannot know that.
    for _ in 1...2 {
        #expect(try await desk.librarian.compare() == ComparisonReport(unchecked: [x]))
        try await desk.expectNoMove(FilingError.fileOfAnotherDocument) { try await desk.correct(x, in: library.b) }
    }

    let shown = try await desk.review.fileInPlace(of: x), paths = library.paths(), files = library.checksums()
    #expect(shown.documentID == x && shown.path == "A/x.pdf" && shown.name == "x.pdf" && shown.size == Int64(letter(2).utf8.count))
    #expect(shown.url.path(percentEncoded: false) == library.url.appending(path: "A/x.pdf").path(percentEncoded: false))
    #expect(shown.sameContentAs == [y] && shown.modified.timeIntervalSinceNow < 1)

    let journal = try store.journal(before: nil, limit: 99), chosen = try await desk.review.useFile(shown)
    #expect(library.paths() == paths && library.checksums() == files)
    #expect(try store.journal(before: nil, limit: 99) == journal)
    #expect(try chosen == desk.document(x) && chosen.metadata == before.metadata && chosen.location == before.location)
    #expect(chosen.state == .filed && chosen.reasons.isEmpty)
    try library.expectConsistentIndex(store, [x, y])
    #expect(try store.text(of: x).isEmpty && store.text(of: y).map(\.text) == [letter(2)])
    #expect(try await desk.librarian.compare() == ComparisonReport())
    _ = try await desk.librarian.readTexts()
    #expect(try store.text(of: x).map(\.text) == [letter(2)])

    // From now on it is a document like every other one.
    #expect(try await desk.correct(x, in: library.b, letterMetadata(title: "Neu")).folderID == library.b.id)
    try library.expectConsistentIndex(store, [x, y])
    #expect(try await desk.undoNewest(x).location == before.location)
    #expect(library.paths() == paths && library.checksums() == files)
    try library.expectConsistentIndex(store, [x, y])

    // But what happened before was about another file, and this one never was in the inbox.
    #expect(try desk.undo.undoableEntry(for: x) == nil)
    try await desk.expectNoMove(FilingError.notUndoable) { _ = try await desk.undo.undo(filing.id) }
    // The other document has nothing to do with it.
    #expect(try await desk.undoNewest(y).location == .inbox(name: "y.pdf"))
    try library.expectConsistentIndex(store, [x, y])
}

/// Also if the file has changed since, so that nothing shows anymore where its content came from.
@Test func movesFromBeforeTheChoiceStayClosed() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, _) = try await desk.twoFiled()
    let filing = try #require(try desk.undo.undoableEntry(for: x))
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    try Data(letter(9).utf8).write(to: library.url.appending(path: "A/x.pdf"))
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [x]))
    try await desk.expectNoMove(FilingError.notUndoable) { _ = try await desk.undo.undo(filing.id) }
    // And after a restart of the Mac.
    let later = ReviewDesk(library, store: try library.restartedStore())
    _ = try await library.services(store: later.parts.store).recovery.run()
    #expect(try later.parts.store.document(x)?.location == .folder(library.a.id, path: "x.pdf"))
    #expect(try later.undo.undoableEntry(for: x) == nil)
}

/// iCloud has given the file another ID. It is what the earlier move was about.
@Test func theSameContentCanStillBeTakenBack() async throws {
    let desk = try ReviewDesk(), (x, y) = try await desk.twoFiled()
    try desk.renew("A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    #expect(try await desk.undoNewest(x).location == .inbox(name: "x.pdf"))
    try desk.library.expectConsistentIndex(desk.store, [x, y])
}

@Test func takesOnlyTheFileThatTheUserHasSeen() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, _) = try await desk.twoFiled()
    let place = library.url.appending(path: "A/x.pdf")
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    let shown = try await desk.review.fileInPlace(of: x)
    // Another file with the same content, the same file with other content, and no file.
    try desk.renew("A/x.pdf")
    try await desk.expectRefusal(FilingError.contentChanged, of: shown)
    // Here only the content shows it: ID, size and date are the same.
    func setDate() throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceReferenceDate: 800_000_000)], ofItemAtPath: place.path(percentEncoded: false))
    }
    try setDate()
    let again = try await desk.review.fileInPlace(of: x), seen = try library.files.entry(at: place)
    try Data(letter(3).utf8).write(to: place)
    try setDate()
    #expect(try library.files.entry(at: place) == seen)
    try await desk.expectRefusal(FilingError.contentChanged, of: again)
    try FileManager.default.removeItem(at: place)
    try await desk.expectRefusal(FilingError.sourceMissing, of: again)
    await #expect(throws: FilingError.sourceMissing) { try await desk.review.fileInPlace(of: x) }
    // Another app keeps it.
    try library.addFile("A/x.pdf", letter(4))
    let last = try await desk.review.fileInPlace(of: x)
    library.files.state.withLock { $0.held = ["x.pdf"] }
    try await desk.expectRefusal(FilingError.store(.notLocal), of: last)
}

@Test func neverTakesAFileThatHasADocument() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    // The user has moved it there, so it has its own ID.
    try FileManager.default.removeItem(at: library.url.appending(path: "A/x.pdf"))
    try library.moveByHand("B/y.pdf", to: "A/x.pdf")
    try await desk.expectRefusal(ReviewError.fileBelongsTo(y), of: try await desk.review.fileInPlace(of: x))
    // With a new ID it can still be the other one, because that has no file.
    try desk.renew("A/x.pdf")
    try await desk.expectRefusal(FilingError.fileOfAnotherDocument, of: try await desk.review.fileInPlace(of: x))
    // Now the app finds out that it is.
    _ = try await desk.librarian.compare()
    #expect(try desk.document(y).location == .folder(library.a.id, path: "x.pdf"))
    try await desk.expectRefusal(ReviewError.fileBelongsTo(y), of: try await desk.review.fileInPlace(of: x))
}

/// Also one that is missing now: the ID says that the file is back.
@Test func neverTakesTheFileOfAMissingDocument() async throws {
    let desk = try ReviewDesk(), (x, y) = try await desk.twoFiled()
    try FileManager.default.removeItem(at: desk.library.url.appending(path: "A/x.pdf"))
    try desk.library.moveByHand("B/y.pdf", to: "A/x.pdf")
    try desk.change(y) { $0.state = .missing }
    try await desk.expectRefusal(ReviewError.fileBelongsTo(y), of: try await desk.review.fileInPlace(of: x))
}

/// The own file is only somewhere else. The comparison finds it.
@Test func doesNotLoseTheOwnFile() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    try library.moveByHand("A/x.pdf", to: "B/own.pdf")
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    try await desk.expectRefusal(FilingError.fileOfAnotherDocument, of: try await desk.review.fileInPlace(of: x))
    #expect(try await desk.librarian.compare() == ComparisonReport(moved: [x]))
    try library.expectConsistentIndex(desk.store, [x, y])
}

/// But if that one was edited as well, no comparison can ever decide, and only the user can.
@Test func theUserCanChooseAgainstAnEditedOwnFile() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled(), before = try desk.document(x)
    try library.moveByHand("A/x.pdf", to: "B/own.pdf")
    try Data(letter(7).utf8).write(to: library.url.appending(path: "B/own.pdf"))
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    #expect(try await desk.librarian.compare() == ComparisonReport(unchecked: [x]))
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    try library.expectConsistentIndex(desk.store, [x, y])
    // The other file is in the index now, as if the index had been built again.
    let all = try desk.store.documents(in: Set(DocumentState.allCases)), own = try #require(all.first { $0.id != x && $0.id != y })
    #expect(all.count == 3 && own.state == .filed && own.reasons.isEmpty && own.location == .folder(library.b.id, path: "own.pdf"))
    #expect(own.fileID == before.fileID && own.folderID == library.b.id && own.metadata?.title == "own")
    #expect(try desk.undo.undoableEntry(for: own.id) == nil && desk.store.confirmedFilings().allSatisfy { $0.documentID != own.id })
    _ = try await desk.librarian.compare()
    _ = try await desk.librarian.readTexts()
    #expect(try desk.store.text(of: own.id).map(\.text) == [letter(7)])
    try library.expectConsistentIndex(desk.store, [x, y, own.id])
    #expect(try await desk.librarian.compare() == ComparisonReport())
}

/// Only where a new index would add it as well.
@Test func addsTheOwnFileOnlyInTheFoldersOfTheList() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    try library.moveByHand("A/x.pdf", to: "own.pdf")
    try Data(letter(7).utf8).write(to: library.url.appending(path: "own.pdf"))
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    #expect(try Set(desk.store.documents(in: Set(DocumentState.allCases)).map(\.id)) == [x, y])
}

/// The user puts the file from before back into the inbox, where it once was. After a restart of the Mac, that
/// must not look as if the move had not happened: two documents would have one file.
@Test func theFileFromBeforeIsNotTheDocumentAnymore() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    let kept = library.root.appending(path: "kept.pdf")
    try FileManager.default.moveItem(at: library.url.appending(path: "A/x.pdf"), to: kept)
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    let chosen = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    try FileManager.default.moveItem(at: kept, to: library.inbox.appending(path: "x.pdf"))
    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    #expect(try store.document(x) == chosen && store.entriesToCheck().isEmpty)
    try library.expectConsistentIndex(store, [x, y])
}

/// The same after a later move. Here the engine has made a document for the file already.
@Test func theFileFromBeforeHasOnlyItsNewDocument() async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), (x, y) = try await desk.twoFiled()
    let kept = library.root.appending(path: "kept.pdf")
    try FileManager.default.moveItem(at: library.url.appending(path: "A/x.pdf"), to: kept)
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    let corrected = try await desk.correct(x, in: library.b)
    let chosen = try #require(library.roots.url(for: corrected.location, folders: try library.store.folders()))
    try FileManager.default.removeItem(at: chosen)
    try FileManager.default.moveItem(at: kept, to: library.inbox.appending(path: "x.pdf"))
    let scene = library.scene(alone: { false })
    try await scene.start()
    try await scene.advance(by: 5)
    await scene.engine.stop()
    let all = Set(DocumentState.allCases), before = try library.store.documents(in: all)
    #expect(before.count == 3)

    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    let documents = try store.documents(in: all)
    #expect(Set(documents.map(\.fileID)).count == documents.count)
    #expect(try store.document(x) == before.first { $0.id == x } && store.entriesToCheck().isEmpty)
    try library.expectConsistentIndex(store, [y])
}

/// A copy is in the place, with the same content, so earlier moves stay open. The first file comes back to the inbox
/// and gets a document there. Also without a word of the user, if the comparison takes the copy.
@Test(arguments: [false, true]) func theFirstFileOfACopyHasOnlyItsNewDocument(isChosen: Bool) async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), (x, y) = try await desk.twoFiled()
    let kept = library.root.appending(path: "kept.pdf"), place = library.url.appending(path: "A/x.pdf")
    try FileManager.default.moveItem(at: place, to: kept)
    try FileManager.default.copyItem(at: kept, to: place)
    if isChosen {
        _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    } else {
        _ = try await desk.librarian.compare()
    }
    try FileManager.default.moveItem(at: kept, to: library.inbox.appending(path: "x.pdf"))
    let scene = library.scene(alone: { false })
    try await scene.start()
    try await scene.advance(by: 5)
    await scene.engine.stop()
    let all = Set(DocumentState.allCases), before = try library.store.documents(in: all)
    #expect(before.count == 3)

    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    let documents = try store.documents(in: all)
    #expect(Set(documents.map(\.fileID)).count == documents.count)
    #expect(try store.document(x) == before.first { $0.id == x } && store.entriesToCheck().isEmpty)
    try library.expectConsistentIndex(store, [x, y])
}

/// A move after the choice was about this file, so it is still checked. Those from before are settled with it.
@Test func aLostMoveAfterTheChoiceIsFound() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    let corrected = try await desk.correct(x, in: library.b)
    guard case .folder(_, let name) = corrected.location else { Issue.record("not filed"); return }
    try library.moveByHand("B/\(name)", to: "A/x.pdf")
    let store = try library.restartedStore(), later = ReviewDesk(library, store: store)
    _ = try await library.services(store: store).recovery.run()
    #expect(try store.document(x)?.location == .folder(library.a.id, path: "x.pdf") && store.entriesToCheck().isEmpty)
    #expect(try store.document(x)?.reasons == [.foundAtOldPlace])
    #expect(try later.undo.undoableEntry(for: x) == nil)
    try library.expectConsistentIndex(store, [x, y])
}

/// The comparison has taken the file that another app has saved. Then a yes of the user changes nothing.
@Test func aYesToTheKnownFileKeepsTheUndo() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    let place = library.url.appending(path: "A/x.pdf")
    try FileManager.default.removeItem(at: place)
    try library.addFile("A/x.pdf", letter(8))
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [x]))
    let filing = try #require(try desk.undo.undoableEntry(for: x))
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    #expect(try desk.undo.undoableEntry(for: x) == filing)
    #expect(try await desk.undo.undo(filing.id).location == .inbox(name: "x.pdf"))
    try library.expectConsistentIndex(desk.store, [x, y])
}

/// A new ID from iCloud, a yes, and then an edit in place: it is the same document all the time.
@Test func aYesToTheSameContentKeepsTheUndoAfterAnEdit() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    let filing = try #require(try desk.undo.undoableEntry(for: x))
    try desk.renew("A/x.pdf")
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    try Data(letter(9).utf8).write(to: library.url.appending(path: "A/x.pdf"))
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [x]))
    #expect(try desk.undo.undoableEntry(for: x) == filing)
    #expect(try await desk.undo.undo(filing.id).location == .inbox(name: "x.pdf"))
    try library.expectConsistentIndex(desk.store, [x, y])
}

/// Without a known checksum, nothing shows that a file with another ID is the one that was moved. So no undo.
@Test(arguments: [false, true]) func anUnknownContentClosesEarlierMoves(hasItsID: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, _) = try await desk.twoFiled()
    let filing = try #require(try desk.undo.undoableEntry(for: x)), place = library.url.appending(path: "A/x.pdf")
    if hasItsID { try Data(letter(8).utf8).write(to: place) } else { try desk.copy("B/y.pdf", over: "A/x.pdf") }
    try desk.change(x) { ($0.sha256, $0.modified) = (nil, nil) }
    _ = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    // Saved as a new file, so that neither ID nor content says anything.
    try FileManager.default.removeItem(at: place)
    try library.addFile("A/x.pdf", letter(9))
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [x]))
    #expect(try desk.undo.undoableEntry(for: x) == (hasItsID ? filing : nil))
}

/// A second yes, to the same file, opens nothing again.
@Test func aSecondYesKeepsEarlierMovesClosed() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, _) = try await desk.twoFiled()
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    let first = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    try await desk.correct(x, in: library.a, letterMetadata(title: "Neu"))
    let correction = try #require(try desk.undo.undoableEntry(for: x))
    let second = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    #expect(first.fileChosenAfter != nil && second.fileChosenAfter == first.fileChosenAfter)
    #expect(try desk.undo.undoableEntry(for: x) == correction)
    _ = try await desk.undo.undo(correction.id)
    #expect(try desk.undo.undoableEntry(for: x) == nil)
}

/// A move that is not settled can still turn out to be about this file or this place.
@Test func waitsForMovesThatAreNotSettled() async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    let waiting = try await desk.scan("Scan 3.pdf", 3)
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    let shown = try await desk.review.fileInPlace(of: x)
    for (id, target) in [(x, "z.pdf"), (waiting, "x.pdf")] {
        let entry = try library.plan(id, to: .folder(library.a.id, path: target), kind: id == x ? .correction : .filing)
        try await desk.expectRefusal(FilingError.unfinished(entry.id), of: shown)
        try desk.store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
    }
    // After a restart of the Mac, the finished moves have to be checked first.
    let later = ReviewDesk(library, store: try library.restartedStore())
    let filing = try #require(try later.parts.store.entriesToCheck().first { $0.documentID == x })
    await #expect(throws: FilingError.unfinished(filing.id)) { try await later.review.useFile(shown) }
    _ = try await library.services(store: later.parts.store).recovery.run()
    _ = try await later.review.useFile(shown)
    try library.expectConsistentIndex(later.parts.store, [x, y])
}

/// In the inbox, the next scan and the review decide.
@Test func asksOnlyAboutTheLibrary() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    await #expect(throws: ReviewError.notInLibrary) { try await desk.review.fileInPlace(of: id) }
}

@Test(arguments: [DocumentState.missing, .review]) func theChoiceSettlesTheDocument(state: DocumentState) async throws {
    let desk = try ReviewDesk(), library = desk.library, (x, y) = try await desk.twoFiled()
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    try desk.change(x) { ($0.state, $0.reasons) = (state, state == .review ? [.fileReplaced] : []) }
    let chosen = try await desk.review.useFile(try await desk.review.fileInPlace(of: x))
    #expect(chosen.state == .filed && chosen.reasons.isEmpty)
    try library.expectConsistentIndex(desk.store, [x, y])
}

@Test func theChoiceWaitsForARunningMove() async throws {
    let desk = try ReviewDesk(), (x, _) = try await desk.twoFiled(), gate = Gate(), filer = desk.parts.filer
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    let shown = try await desk.review.fileInPlace(of: x), before = try desk.document(x)
    let move = Task { try await filer.exclusively { await gate.wait() } }
    try await Task.sleep(for: .milliseconds(30))
    let choice = Task { try await desk.review.useFile(shown) }
    try await until("it waits") { await filer.numberWaiting == 1 }
    #expect(try desk.document(x) == before)
    gate.open()
    try await move.value
    #expect(try await choice.value.fileID != before.fileID)
}

/// With the engine, the search finds the content at once, and nothing is open anymore.
@Test func theEngineReadsTheChosenFile() async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), (x, y) = try await desk.twoFiled(), scene = library.scene()
    let review = ReviewService(desk.parts) { await scene.engine.storeChanged(after: $0) }
    try desk.copy("B/y.pdf", over: "A/x.pdf")
    try await scene.start()
    #expect(await scene.engine.uncheckedDocuments == [x])
    _ = try await review.useFile(try await review.fileInPlace(of: x))
    #expect(await scene.engine.uncheckedDocuments.isEmpty)
    try await scene.rest()
    #expect(await scene.engine.uncheckedDocuments.isEmpty)
    #expect(try await Set(library.store.search("1002", limit: 9).map(\.documentID)) == [x, y])
    #expect(try await library.store.search("1001", limit: 9).isEmpty)
}
