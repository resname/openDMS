import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

// MARK: Confirming

@Test func filesAConfirmedDocument() async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan(), before = library.checksums()
    #expect(try desk.review.proposedName(for: id, metadata: letterMetadata()) == letterName)
    let filed = try await desk.confirm(id, letterMetadata(tags: ["neu"]))
    #expect(filed.location == .folder(library.a.id, path: letterName) && filed.folderID == library.a.id)
    #expect(filed.state == .filed && filed.reasons.isEmpty && filed.filedAt != nil)
    #expect(filed.metadata == letterMetadata(tags: ["neu"]) && filed.originalName == "Scan 1.pdf")
    let entry = try #require(try desk.store.journal(for: id).first)
    #expect(entry.kind == .filing && entry.trigger == .user && entry.state == .done)
    let decision = try #require(try desk.store.decisions().first)
    #expect(decision.folderCorrect && decision.dateCorrect && decision.senderCorrect && decision.isActive)
    #expect(decision.folderID == library.a.id && decision.metadata == filed.metadata)
    #expect(try desk.store.confirmedFilings().map(\.documentID) == [id])
    try library.expectConsistentIndex(library.store, [id])

    #expect(try await desk.undoNewest(id).location == .inbox(name: "Scan 1.pdf"))
    #expect(try desk.store.confirmedFilings().isEmpty)
    #expect(library.checksums() == before)
}

@Test func marksOnlyWhatEqualsTheSuggestion() async throws {
    let desk = try ReviewDesk(), a = desk.library.a, b = desk.library.b
    let cases: [(Folder, DocumentMetadata, [Bool])] = [
        (b, letterMetadata(), [false, true, true]), (a, letterMetadata(date: "2026-03-15"), [true, false, true]),
        (a, letterMetadata(date: nil), [true, false, true]), (a, letterMetadata(sender: "Musterhaus"), [true, true, false]),
        (a, letterMetadata(sender: nil), [true, true, false]), (a, letterMetadata(title: "Anderer"), [true, true, true]),
    ]
    for (number, (folder, metadata, expected)) in cases.enumerated() {
        let id = try await desk.scan("\(number).pdf", number)
        try await desk.confirm(id, in: folder, metadata)
        let decision = try #require(try desk.store.latestDecision(for: id))
        #expect([decision.folderCorrect, decision.dateCorrect, decision.senderCorrect] == expected, "\(number)")
    }
    let id = try await desk.library.addDocument(at: .inbox(name: "no answer.pdf"))
    try await desk.confirm(id, letterMetadata(date: nil))
    let decision = try #require(try desk.store.latestDecision(for: id))
    #expect(!decision.folderCorrect && !decision.dateCorrect && !decision.senderCorrect)
}

@Test(arguments: [
    (letterMetadata(date: nil), "Musterhaus Versicherung AG – Beitragsrechnung.pdf"),
    (letterMetadata(sender: nil), "2026-03-14 Beitragsrechnung.pdf"), (letterMetadata(sender: " \n"), "2026-03-14 Beitragsrechnung.pdf"),
    (letterMetadata(type: ""), letterName), (letterMetadata(sender: nil, type: "", date: nil, title: ""), "Scan 1.pdf"),
])
func leavesOutWhatTheUserLeavesEmpty(metadata: DocumentMetadata, name: String) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    #expect(try desk.review.proposedName(for: id, metadata: metadata) == name)
    let filed = try await desk.confirm(id, metadata)
    #expect(filed.location == .folder(desk.library.a.id, path: name))
    #expect(filed.metadata?.sender == (metadata.sender == letterMetadata().sender ? metadata.sender : nil))
}

/// Whatever the app has found out, the user decides.
@Test func filesWithEveryReason() async throws {
    let desk = try ReviewDesk(), known = try await desk.scan("known.pdf")
    try await desk.confirm(known)
    let reasons: [ReviewReason] = [
        .noFolderFits, .tooLittleText, .dateMissing, .dateInFuture, .dateNotInText, .senderMissing, .senderNotInText, .yearMissing,
        .yearNotInText, .contradictsPastFiling(usualFolder: desk.library.b.id), .duplicate(of: known), .iCloudConflict,
        .invalidAnswer, .damaged, .passwordProtected, .modelRefused, .returnedByUndo, .bothCopiesFound, .exclusiveMoveUnsupported,
        .moveFailed, .foundAtOldPlace, .dateDoubtful, .senderDoubtful, .yearDoubtful, .firstOfItsKind, .textTooLong, .textIncomplete,
        .recognitionFailed, .processingInterrupted, .unexpectedError("x 1"), .folderUnavailable(desk.library.b.id), .otherMoveUnfinished,
    ]
    for (number, reason) in reasons.enumerated() {
        let id = try await desk.scan("\(number).pdf", reasons: [reason])  // All have the same content.
        let filed = try await desk.confirm(id, letterMetadata(title: "\(number)"))
        #expect(filed.reasons.isEmpty && filed.location.isInInbox == false, "\(reason)")
    }
    #expect(desk.library.checksums().values.reduce(0, +) == reasons.count + 1)
}

@Test func neverOverwritesAFile() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.library.addFile("A/\(letterName)", "another")
    let before = desk.library.checksums()
    #expect(try await desk.confirm(id).location == .folder(desk.library.a.id, path: FileNamer.withSuffix(letterName, 2)))
    #expect(desk.library.checksums() == before)
}

@Test func usesTheYearOnlyIfThereIsOne() async throws {
    let desk = try ReviewDesk()
    var folder = desk.library.a
    folder.subfolderPerYear = true
    try desk.store.save(folder)
    let ids = [try await desk.scan("1.pdf", 1), try await desk.scan("2.pdf", 2)]
    #expect(try await desk.confirm(ids[0]).location == .folder(folder.id, path: "2025/\(letterName)"))
    #expect(try await desk.confirm(ids[1], letterMetadata(year: nil)).location == .folder(folder.id, path: letterName))
}

@Test func movesOnlyOnceIfTheUserConfirmsTwice() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    async let first = desk.confirm(id), second = desk.confirm(id)
    #expect(try await [first.location, second.location] == Array(repeating: .folder(desk.library.a.id, path: letterName), count: 2))
    #expect(try desk.store.journal(for: id).count == 1 && desk.store.confirmedFilings().count == 1)
}

// MARK: New folders

@Test func createsANewFolderOnlyWhenTheUserConfirms() async throws {
    let desk = try ReviewDesk(), library = desk.library, url = library.url.appending(path: "Auto")
    let id = try await desk.scan(suggesting: nil, newFolder: "Auto")
    _ = try desk.review.proposedName(for: id, metadata: letterMetadata())
    #expect(try library.files.entry(at: url) == nil && desk.store.folders().count == 2)
    let filed = try await desk.review.confirm(id, Confirmation(folder: .new(name: "Auto"), metadata: letterMetadata()))
    let folder = try #require(try desk.store.folders().last)
    #expect(folder.path == "Auto" && folder.isActive && filed.location == .folder(folder.id, path: letterName))
    #expect(try desk.store.decisions().map(\.folderCorrect) == [true])
    try library.expectConsistentIndex(library.store, [id])
}

@Test func refusesNamesThatNoFolderCanHave() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.library.addFile("file")
    let names: [(String, ReviewError)] = [
        ("", .folderNameInvalid), (" ", .folderNameInvalid), ("..", .folderNameInvalid), ("none", .folderNameInvalid),
        (String(repeating: "ü", count: 90), .folderNameInvalid), ("a", .folderNameTaken), ("file", .folderNameTaken),
        ("_Inbox", .folderNameTaken),
    ]
    for (name, error) in names {
        try await desk.expectNoMove(error) {
            _ = try await desk.review.confirm(id, Confirmation(folder: .new(name: name), metadata: letterMetadata()))
        }
    }
    #expect(try desk.document(id).state == .review)
}

/// The same rules as for the names of documents.
@Test(arguments: [(" Auto ", "Auto"), ("Steuer: 2025", "Steuer- 2025"), ("a/b", "a-b"), (".x", "x"), ("U\u{308}ber", "Über"), ("A ", "A")])
func makesTheNameOfANewFolderSafe(text: String, name: String) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    #expect(FolderService.usableName(for: text) == name)
    let filed = try await desk.review.confirm(id, Confirmation(folder: .new(name: text), metadata: letterMetadata()))
    #expect(try desk.store.folders().first { $0.id == filed.folderID }?.path == name)
}

/// The folder stays, and the user can simply confirm again.
@Test func keepsTheNewFolderIfTheMoveFails() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    let confirmation = Confirmation(folder: .new(name: "Auto"), metadata: letterMetadata())
    desk.library.files.failNextMoves(.noSpace)
    await #expect(throws: FilingError.store(.noSpace)) { try await desk.review.confirm(id, confirmation) }
    #expect(try desk.document(id).state == .review && desk.document(id).location == .inbox(name: "Scan 1.pdf"))
    #expect(try desk.store.folders().map(\.path) == ["A", "B", "Auto"] && desk.store.confirmedFilings().isEmpty)
    #expect(try await desk.review.confirm(id, confirmation).state == .filed)
    #expect(try desk.store.folders().count == 3 && desk.store.confirmedFilings().count == 1)
}

// MARK: Files that changed in the meantime

/// On the iPhone. The name for the library still ends like the file.
@Test func followsAFileThatWasRenamedBeforeItIsConfirmed() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan("Scan 1.jpg")
    try desk.library.moveByHand("_Inbox/Scan 1.jpg", to: "_Inbox/Other.jpeg")
    try desk.library.addFile("_Inbox/Scan 1.jpg", "the next scan")
    let filed = try await desk.confirm(id)
    #expect(filed.location == .folder(desk.library.a.id, path: letterName.replacing(".pdf", with: ".jpeg")))
    #expect(try desk.store.journal(for: id).map(\.source) == [.inbox(name: "Other.jpeg")])
    try desk.library.expectConsistentIndex(desk.store, [id])
}

/// Nobody has confirmed sender and type, so this is no decision.
@Test(arguments: ["B/by hand.pdf", "Unknown/x.pdf"])
func movesNothingThatTheUserHasFiledByHand(path: String) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try library.addFolder("Unknown")
    try library.moveByHand("_Inbox/Scan 1.pdf", to: path)
    // The second time, the index knows it already, as after a scan of the engine.
    for _ in 1...2 {
        try await desk.expectNoMove(ReviewError.movedByHand) {
            _ = try await desk.review.confirm(id, Confirmation(folder: .new(name: "Auto"), metadata: letterMetadata()))
        }
        let document = try desk.document(id)
        #expect(document.state == .filed && document.reasons.isEmpty && document.filedAt != nil)
        #expect(document.location == (path.hasPrefix("B") ? .folder(library.b.id, path: "by hand.pdf") : .library(path: path)))
        #expect(document.folderID == (path.hasPrefix("B") ? library.b.id : nil))
    }
    #expect(try desk.store.decisions().isEmpty)
    // From now on, it can be corrected like any other.
    #expect(try await desk.correct(id, letterMetadata(title: "x")).folderID == library.a.id)
    #expect(try desk.store.journal(for: id).map(\.kind) == [.correction])
}

@Test(arguments: [false, true]) func movesNothingIfTheFileIsDeleted(isInTrash: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    if isInTrash {
        try library.addFolder(".Trash")
        try library.moveByHand("_Inbox/Scan 1.pdf", to: ".Trash/Scan 1.pdf")
    } else {
        try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    }
    for _ in 1...2 {
        try await desk.expectNoMove(FilingError.sourceMissing) {
            _ = try await desk.review.confirm(id, Confirmation(folder: .new(name: "Auto"), metadata: letterMetadata()))
        }
        #expect(try desk.document(id).state == .missing)
    }
}

/// Not everything can be searched, so nobody can say that it is gone.
@Test func neverCallsADocumentMissingOnAGuess() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.library.moveByHand("_Inbox/Scan 1.pdf", to: "B/by hand.pdf")
    desk.library.files.state.withLock { $0.unreadable = ["B"] }
    await #expect(throws: FilingError.store(.accessLost)) { try await desk.confirm(id) }
    #expect(try desk.document(id).state == .review)
}

/// The disk is disconnected while the app looks for the file, at any moment.
@Test func neverCallsADocumentMissingIfTheDiskIsGone() async throws {
    for number in 1...12 {
        let library = try TestLibrary(), id = try await ReviewDesk(library).scan()
        let away = library.root.appending(path: "away")
        let files = HookedFiles(library.files, before: { call in
            if call.number == number { try FileManager.default.moveItem(at: library.url, to: away) }
        })
        let desk = ReviewDesk(library, files: files)
        await #expect(throws: FilingError.self, "call \(number)") { try await desk.confirm(id) }
        #expect(try desk.document(id).state == .review, "call \(number)")
        try FileManager.default.moveItem(at: away, to: library.url)
        #expect(library.paths() == ["_Inbox/Scan 1.pdf"] && library.checksums().count == 1, "call \(number)")
        #expect(try await ReviewDesk(library).confirm(id).state == .filed, "call \(number)")
    }
}

@Test(arguments: [false, true]) func readsAChangedFileAgainInsteadOfFilingIt(atomically: Bool) async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.library.edit("_Inbox/Scan 1.pdf", atomically: atomically)
    for _ in 1...2 {
        try await desk.expectNoMove(FilingError.contentChanged) {
            _ = try await desk.review.confirm(id, Confirmation(folder: .new(name: "Auto"), metadata: letterMetadata()))
        }
        #expect(try desk.document(id).state == .pending)
        // The user has decided about it, so the engine must not file the new content alone.
        #expect(try desk.document(id).reasons == [.returnedByUndo])
    }
}

/// iCloud or an app can give the same content another file ID.
@Test func filesTheSameContentWithANewID() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan(), file = desk.library.inbox.appending(path: "Scan 1.pdf")
    let old = try desk.document(id).fileID
    try Data(letter().utf8).write(to: file, options: .atomic)
    let filed = try await desk.confirm(id)
    #expect(filed.state == .filed && filed.fileID != old)
    try desk.library.expectConsistentIndex(desk.store, [id])
}

@Test func waitsForAnInterruptedMove() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    let entry = try desk.library.plan(id, to: .folder(desk.library.b.id, path: "x.pdf"))
    try await desk.expectNoMove(FilingError.unfinished(entry.id)) { try await desk.confirm(id) }
    try await desk.expectNoMove(FilingError.unfinished(entry.id)) { try await desk.review.leaveInInbox(id) }
    try await desk.expectNoMove(FilingError.unfinished(entry.id)) { try await desk.review.processAgain(id) }
}

enum FailedConfirmation: CaseIterable, Sendable { case folderNameInvalid, folderNameTaken, folderMissing, onlyInICloud, noSpace }

/// None of these says anything about the file. So the document goes on as before: it is analyzed, or it stays
/// where the user has left it. But the user has decided about it, so the app never files it alone.
@Test(arguments: [DocumentState.pending, .waitingForICloud, .leftInInbox, .review], FailedConfirmation.allCases)
func aFailedConfirmationKeepsTheState(state: DocumentState, failure: FailedConfirmation) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    try desk.change(id) { ($0.state, $0.reasons) = (state, []) }
    var folder = FolderSelection.existing(library.a.id)
    switch failure {
    case .folderNameInvalid: folder = .new(name: "..")
    case .folderNameTaken: folder = .new(name: "a")
    case .folderMissing: folder = .existing(FolderID())
    case .onlyInICloud: library.files.failNextMoves(.notLocal)
    case .noSpace: library.files.failNextMoves(.noSpace)
    }
    await #expect(throws: (any Error).self) {
        try await desk.review.confirm(id, Confirmation(folder: folder, metadata: letterMetadata()))
    }
    let document = try desk.document(id)
    #expect(document.state == state && document.location == .inbox(name: "Scan 1.pdf"))
    #expect(try document.reasons.contains(.returnedByUndo) && desk.store.confirmedFilings().isEmpty)
    let filed = try await desk.confirm(id)
    #expect(filed.state == .filed && filed.reasons.isEmpty)
}

/// Otherwise nobody would read it later for the search.
@Test func aDocumentConfirmedBeforeItWasReadHasNoText() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.change(id) { ($0.state, $0.reasons) = (.pending, []) }
    #expect(try await desk.confirm(id).state == .filed)
    #expect(try desk.store.text(of: id).isEmpty)
}

/// Says nothing about iCloud.
@Test func tellsACancelledDecisionFromAFileInICloud() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    desk.library.files.failNextMoves(.notLocal)
    await #expect(throws: FilingError.store(.notLocal)) { try await desk.confirm(id) }
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await desk.confirm(id)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(try desk.document(id).state == .review)
}

// MARK: Another file at the place of the document

/// After a crash, another file is in `A`, and the original is gone. Confirming it says that it is the document.
@Test(arguments: [true, false]) func takesOverAReplacedFile(inItsPlace: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    _ = try library.plan(id, to: .folder(library.a.id, path: letterName))
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    try library.addFile("A/\(letterName)", "saved by another app")
    _ = try await library.services().recovery.run()
    #expect(try desk.document(id).reasons.contains(.fileReplaced))
    let before = library.checksums(), moves = try desk.store.journal(for: id).count
    let filed = try await desk.confirm(id, in: inItsPlace ? library.a : library.b)
    #expect(filed.state == .filed && filed.reasons.isEmpty)
    #expect(library.paths() == ["\(inItsPlace ? "A" : "B")/\(letterName)"])
    #expect(try desk.store.journal(for: id).count == moves + (inItsPlace ? 0 : 1))
    #expect(try desk.store.confirmedFilings().map(\.documentID) == [id])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The file that the user looked at is gone as well. A copy of the original is not what was confirmed.
@Test func neverTakesACopyForAReplacedFile() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.change(id) { ($0.reasons, $0.fileID) = ([.fileReplaced], 7) }
    try desk.library.moveByHand("_Inbox/Scan 1.pdf", to: "B/copy.pdf")
    try await desk.expectNoMove(FilingError.sourceMissing) { try await desk.confirm(id) }
}

// MARK: Leaving and processing again

@Test func leavesAndProcessesAgain() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan(reasons: [.returnedByUndo, .dateDoubtful])
    try await desk.review.leaveInInbox(id)
    #expect(try desk.document(id).state == .leftInInbox && desk.library.paths() == ["_Inbox/Scan 1.pdf"])
    try await desk.review.processAgain(id)
    // It is still never filed without the user.
    #expect(try desk.document(id).state == .pending && desk.document(id).reasons == [.returnedByUndo])
    for _ in 1...3 { _ = try desk.store.countAttempt(for: id) }
    try await desk.review.processAgain(id)
    #expect(try desk.store.countAttempt(for: id) == 1)
    try await desk.review.leaveInInbox(id)
    #expect(try await desk.confirm(id).state == .filed)
    await #expect(throws: ReviewError.notInInbox) { try await desk.review.leaveInInbox(id) }
    await #expect(throws: ReviewError.notInInbox) { try await desk.review.processAgain(id) }
    await #expect(throws: FilingError.sourceMissing) { try await desk.review.processAgain(DocumentID()) }
    #expect(try desk.document(id).state == .filed)
}

enum NewPlace: CaseIterable, Sendable { case library, trash, nowhere, subfolderOfInbox }

/// Otherwise it would stay in the inbox of the app forever.
@Test(arguments: NewPlace.allCases) func leavesNoFileThatIsNotInTheInbox(place: NewPlace) async throws {
    let desk = try ReviewDesk(), library = desk.library, id = try await desk.scan()
    let isDeleted = place != .library
    switch place {
    case .library: try library.moveByHand("_Inbox/Scan 1.pdf", to: "B/x.pdf")
    case .trash:
        try library.addFolder(".Trash")
        try library.moveByHand("_Inbox/Scan 1.pdf", to: ".Trash/Scan 1.pdf")
    case .nowhere: try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    case .subfolderOfInbox:
        try library.addFolder("_Inbox/Sub")
        try library.moveByHand("_Inbox/Scan 1.pdf", to: "_Inbox/Sub/Scan 1.pdf")
    }
    if isDeleted {
        try await desk.expectNoMove(FilingError.sourceMissing) { try await desk.review.leaveInInbox(id) }
    } else {
        try await desk.expectNoMove(ReviewError.movedByHand) { try await desk.review.leaveInInbox(id) }
    }
    #expect(try desk.document(id).state == (isDeleted ? .missing : .filed))
    if !isDeleted { #expect(try desk.document(id).location == .folder(library.b.id, path: "x.pdf")) }
}

@Test func leavesAFileThatWasRenamed() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.library.moveByHand("_Inbox/Scan 1.pdf", to: "_Inbox/Other.pdf")
    try await desk.review.leaveInInbox(id)
    #expect(try desk.document(id).state == .leftInInbox && desk.document(id).location == .inbox(name: "Other.pdf"))
}
