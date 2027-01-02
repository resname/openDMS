import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// A letter in the inbox that would be filed alone: the setting is on, and the user has filed two of
/// its kind into `A`.
private struct Scene {
    let library: TestLibrary
    let id: DocumentID
    let checksums: [String: Int]
    var file: URL { library.inbox.appending(path: "Scan 1.pdf") }

    init(_ content: String = letter(), confirmed: Int = 2, prepare: (TestLibrary) async throws -> Void = { _ in }) async throws {
        library = try TestLibrary()
        try await library.confirmLetters(confirmed)
        try await prepare(library)
        id = try await library.addDocument(content: content, state: .pending)
        checksums = library.checksums()
    }

    func process(_ parts: EngineParts? = nil) async throws -> DocumentProcessor.Outcome {
        let parts = parts ?? library.parts()
        let folders = FolderService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
        return try await DocumentProcessor(parts, folders: folders).process(id, with: parts.classifier)
    }

    func document() throws -> Document { try #require(try library.store.document(id)) }

    func expectReview(_ reasons: [ReviewReason], sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try document().state == .review, sourceLocation: sourceLocation)
        #expect(try document().reasons == reasons, sourceLocation: sourceLocation)
        try expectNothingMoved(sourceLocation: sourceLocation)
    }

    /// The document is as before, and its next attempt is the first one that counts.
    func expectPending(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try document().state == .pending, sourceLocation: sourceLocation)
        #expect(try library.store.countAttempt(for: id) == 1, sourceLocation: sourceLocation)
        try expectNothingMoved(sourceLocation: sourceLocation)
    }

    func expectNothingMoved(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(library.checksums() == checksums, sourceLocation: sourceLocation)
        #expect(try library.store.journal(for: id).isEmpty, sourceLocation: sourceLocation)
    }
}

// MARK: Filing alone

@Test func filesAKnownKindOfDocumentAlone() async throws {
    let scene = try await Scene(), decisions = try scene.library.store.decisions()
    #expect(try await scene.process() == .filed)
    let document = try scene.document(), store = scene.library.store
    #expect(document.location == .folder(scene.library.a.id, path: letterName))
    #expect(document.state == .filed && document.reasons.isEmpty && document.filedAt != nil)
    #expect(document.metadata?.sender == "Musterhaus Versicherung AG")
    #expect(try store.journal(for: scene.id).map(\.trigger) == [.automatic])
    #expect(try store.text(of: scene.id).map(\.text) == [letter()])
    #expect(try store.latestSuggestion(for: scene.id)?.modelID == "stub")
    // Otherwise the app would learn from its own mistakes.
    #expect(try store.decisions() == decisions)
    #expect(scene.library.checksums() == scene.checksums)
    try scene.library.expectConsistentIndex(store, [scene.id])
}

@Test func asksIfTheUserHasNotAllowedIt() async throws {
    let scene = try await Scene()
    #expect(try await scene.process(scene.library.parts(alone: { false })) == .review)
    try scene.expectReview([.needsConfirmation])
    #expect(try scene.document().metadata?.title == "Beitragsrechnung")
}

/// With a model that passed the measurement, the app starts after the first 30 documents.
@Test(arguments: [(29, "stub"), (30, "stub"), (30, "another model")])
func startsToFileAloneAfterTheFirstDocuments(confirmed: Int, passed: String) async throws {
    let scene = try await Scene(confirmed: confirmed), isAllowed = confirmed == 30 && passed == "stub"
    let parts = scene.library.parts(settings: { EngineSettings(modelsThatPassed: [passed]) })
    #expect(try await scene.process(parts) == (isAllowed ? .filed : .review))
    #expect(try scene.document().reasons == (isAllowed ? [] : [.needsConfirmation]))
}

/// The user chooses another model while the text is read, or while the old one answers. Nobody can say
/// then which one has answered.
@Test(arguments: [false, true], ["old", "new"])
func neverTakesTheAnswerOfOneModelForThatOfAnother(duringTheAnswer: Bool, passed: String) async throws {
    let scene = try await Scene(confirmed: 30), manager = Mutex<ModelManager?>(nil), choice = Mutex<Task<Void, any Error>?>(nil)
    @Sendable func chooseTheNewOne() -> Task<Void, any Error> { Task { try await manager.withLock { $0! }.select(.qwen4B) } }
    let old = ModelStub(id: "old") { _ in
        if duringTheAnswer {
            choice.withLock { $0 = chooseTheNewOne() }
            while await manager.withLock({ $0! }).numberWaiting == 0 { try await Task.sleep(for: .milliseconds(2)) }
        }
        return letterAnswer()
    }
    let new = ModelStub(id: "new"), models = ModelManager(factory: { $0 == .apple ? old : new })
    manager.withLock { $0 = models }
    try await models.select(.apple)
    let recognizer = PlainTextRecognizer { _, number in if !duringTheAnswer, number == 1 { try await chooseTheNewOne().value } }
    let parts = scene.library.parts(recognizer: recognizer, model: models, settings: { EngineSettings(modelsThatPassed: [passed]) })

    let first = try await scene.process(parts)
    try await choice.withLock { $0 }?.value
    // If the answer was there before the change, it still counts as that of the old one.
    #expect(first == .changed || duringTheAnswer && first == (passed == "old" ? .filed : .review))
    let second = first == .changed ? try await scene.process(parts) : first
    let used = try #require(try scene.library.store.latestSuggestion(for: scene.id)).modelID
    #expect(second == (used == passed ? .filed : .review))
    #expect(used == (new.requests.isEmpty ? "old" : "new"))
}

@Test(arguments: [0, 1])
func asksAboutANewKindOfDocument(confirmed: Int) async throws {
    let scene = try await Scene(confirmed: confirmed)
    #expect(try await scene.process() == .review)
    try scene.expectReview([.firstOfItsKind])
}

/// The user can switch it off or correct a document while the model is thinking.
@Test func whatCountsIsTheLastWordOfTheUser() async throws {
    let isOn = Mutex(true), scene = try await Scene()
    let switchingOff = ModelStub { _ in isOn.withLock { $0 = false }; return letterAnswer() }
    #expect(try await scene.process(scene.library.parts(model: switchingOff, alone: { isOn.withLock { $0 } })) == .review)
    try scene.expectReview([.needsConfirmation])

    let other = try await Scene(), library = other.library
    let correcting = ModelStub { _ in
        let filed = try library.store.documents(in: [.filed])[0]
        _ = try await library.services().undo.undo(library.store.journal(for: filed.id)[0].id)
        return letterAnswer()
    }
    #expect(try await other.process(library.parts(model: correcting)) == .review)
    #expect(try other.document().reasons == [.firstOfItsKind])
}

@Test func filesIntoTheSubfolderOfTheYear() async throws {
    let scene = try await Scene {
        var folder = $0.a
        folder.subfolderPerYear = true
        try $0.store.save(folder)
    }
    #expect(try await scene.process() == .filed)
    #expect(try scene.document().location == .folder(scene.library.a.id, path: "2025/\(letterName)"))
}

// MARK: Reasons to ask

private struct Doubt: CustomTestStringConvertible, Sendable {
    let testDescription: String
    var text = letter()
    var answer = letterAnswer()
    let reasons: [ReviewReason]
}

@Test(arguments: [
    Doubt(testDescription: "no folder", answer: letterAnswer(folder: "NONE"), reasons: [.noFolderFits]),
    Doubt(testDescription: "little text", text: "Köln", reasons: [.tooLittleText]),
    Doubt(testDescription: "no date", answer: letterAnswer(date: ""), reasons: [.dateMissing]),
    Doubt(testDescription: "future", text: letter() + ", 1. Mai 2027", answer: letterAnswer(date: "2027-05-01"), reasons: [.dateInFuture]),
    Doubt(testDescription: "other date", answer: letterAnswer(date: "2026-03-15"), reasons: [.dateNotInText]),
    Doubt(testDescription: "no sender", answer: letterAnswer(sender: ""), reasons: [.senderMissing]),
    Doubt(testDescription: "other sender", answer: letterAnswer(sender: "Nordlicht Energie"), reasons: [.senderNotInText]),
])
private func asksIfACheckFails(doubt: Doubt) async throws {
    let scene = try await Scene(doubt.text)
    #expect(try await scene.process(scene.library.parts(model: ModelStub { _ in doubt.answer })) == .review)
    try scene.expectReview(doubt.reasons)
}

@Test func asksIfTheYearIsMissing() async throws {
    let scene = try await Scene {
        var folder = $0.a
        folder.subfolderPerYear = true
        try $0.store.save(folder)
    }
    #expect(try await scene.process(scene.library.parts(model: ModelStub { _ in letterAnswer(year: "") })) == .review)
    try scene.expectReview([.yearMissing])
}

@Test func asksIfTheUserHasFiledItElsewhereBefore() async throws {
    let scene = try await Scene()
    #expect(try await scene.process(scene.library.parts(model: ModelStub { _ in letterAnswer(folder: "B") })) == .review)
    try scene.expectReview([.contradictsPastFiling(usualFolder: scene.library.a.id)])
}

@Test(arguments: [(ClassifierError.refused, ReviewReason.modelRefused), (.invalidAnswer, .invalidAnswer), (.contextTooLong, .textTooLong)])
func asksWithoutASuggestion(error: ClassifierError, reason: ReviewReason) async throws {
    let scene = try await Scene()
    #expect(try await scene.process(scene.library.parts(model: ModelStub { _ in throw error })) == .review)
    try scene.expectReview([reason])
    let answer = try #require(try scene.library.store.latestSuggestion(for: scene.id))
    #expect(answer.suggestion == nil)
}

@Test(arguments: [(TextRecognitionError.damaged, ReviewReason.damaged), (.passwordProtected, .passwordProtected)])
func asksIfTheFileCannotBeRead(error: TextRecognitionError, reason: ReviewReason) async throws {
    let scene = try await Scene(), model = ModelStub()
    let recognizer = PlainTextRecognizer { _, _ in throw error }
    #expect(try await scene.process(scene.library.parts(recognizer: recognizer, model: model)) == .review)
    try scene.expectReview([reason])
    #expect(model.requests.isEmpty)
}

@Test func asksIfAPageWasNotReadCompletely() async throws {
    let scene = try await Scene()
    #expect(try await scene.process(scene.library.parts(recognizer: PlainTextRecognizer(isComplete: false))) == .review)
    try scene.expectReview([.textIncomplete])
}

@Test func namesTheKnownDocument() async throws {
    let scene = try await Scene()
    #expect(try await scene.process() == .filed)
    let second = try await scene.library.addDocument(at: .inbox(name: "Scan 2.pdf"), content: letter(), state: .pending)
    let parts = scene.library.parts()
    let folders = FolderService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
    #expect(try await DocumentProcessor(parts, folders: folders).process(second, with: parts.classifier) == .review)
    #expect(try scene.library.store.document(second)?.reasons == [.duplicate(of: scene.id)])
    #expect(FileManager.default.fileExists(atPath: scene.library.inbox.appending(path: "Scan 2.pdf").path(percentEncoded: false)))
}

/// Whatever is read in the document, only the user can settle it.
@Test(arguments: [ReviewReason.returnedByUndo, .foundAtOldPlace, .fileReplaced, .bothCopiesFound])
func neverFilesAReturnedDocumentAlone(reason: ReviewReason) async throws {
    let scene = try await Scene()
    var document = try scene.document()
    document.reasons = [reason]
    if reason == .fileReplaced { document.fileID = 7 }
    try scene.library.store.save(document)
    #expect(try await scene.process() == .review)
    try scene.expectReview([reason])
    // It is how `Filer` knows that the user has not confirmed the file.
    #expect(try scene.document().fileID == document.fileID)
    #expect(try scene.document().metadata?.title == "Beitragsrechnung")
}

// MARK: Changes meanwhile

@Test func dropsADocumentThatDisappears() async throws {
    let scene = try await Scene(), file = scene.file, model = ModelStub()
    let recognizer = PlainTextRecognizer { _, _ in
        try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appending(path: "other.pdf"))
        throw FileStoreError.notFound
    }
    #expect(try await scene.process(scene.library.parts(recognizer: recognizer, model: model)) == .changed)
    try scene.expectPending()
    #expect(model.requests.isEmpty)
}

@Test(arguments: [false, true])
func neverFilesWhatWasNotRead(atomically: Bool) async throws {
    let scene = try await Scene(), library = scene.library
    let model = ModelStub { _ in
        try library.edit("_Inbox/Scan 1.pdf", atomically: atomically)
        return letterAnswer()
    }
    #expect(try await scene.process(library.parts(model: model)) == .changed)
    #expect(try scene.document().state == .pending)
    #expect(try library.store.journal(for: scene.id).isEmpty && library.store.text(of: scene.id).isEmpty)
    #expect(try library.store.countAttempt(for: scene.id) == 1)
}

/// Between the last look and the move.
@Test func startsOverIfTheFileChangesBeforeItsMove() async throws {
    let scene = try await Scene(), library = scene.library
    let parts = library.parts(alone: {
        try? library.edit("_Inbox/Scan 1.pdf", atomically: false)
        return true
    })
    #expect(try await scene.process(parts) == .changed)
    #expect(try scene.document().state == .pending && library.store.journal(for: scene.id).isEmpty)
}

/// The scan finds out whose file it is. This attempt is not the fault of the document.
@Test func startsOverIfTheFileOfAnotherDocumentTakesItsPlace() async throws {
    let scene = try await Scene(), library = scene.library, file = scene.file
    _ = try await library.addDocument(at: .folder(library.b.id, path: "y.pdf"), content: letter(2), state: .filed)
    let parts = library.parts(alone: {
        try? Data(letter(2).utf8).write(to: file, options: .atomic)
        return true
    })
    #expect(try await scene.process(parts) == .changed)
    #expect(try scene.document().state == .pending && library.store.journal(for: scene.id).isEmpty)
    #expect(try library.store.countAttempt(for: scene.id) == 1)
}

@Test func keepsWhatTheUserDidMeanwhile() async throws {
    let scene = try await Scene(), library = scene.library, id = scene.id
    let model = ModelStub { _ in
        var document = try #require(try library.store.document(id))
        document.state = .leftInInbox
        try library.store.save(document)
        return letterAnswer()
    }
    #expect(try await scene.process(library.parts(model: model)) == .changed)
    #expect(try scene.document().state == .leftInInbox)
    try scene.expectNothingMoved()
}

// MARK: Folders

@Test func followsAFolderThatWasJustRenamed() async throws {
    let scene = try await Scene { library in
        _ = try await library.folderService().refresh()
        try library.moveByHand("A", to: "New")
    }
    #expect(try await scene.process() == .filed)
    #expect(FileManager.default.fileExists(atPath: scene.library.url.appending(path: "New/\(letterName)").path(percentEncoded: false)))
}

@Test func asksIfTheFolderIsMissing() async throws {
    let scene = try await Scene()
    try FileManager.default.moveItem(at: scene.library.url.appending(path: "A"), to: scene.library.root.appending(path: "A"))
    #expect(try await scene.process() == .review)
    #expect(try scene.document().reasons == [.folderUnavailable(scene.library.a.id)])
    #expect(try scene.library.store.journal(for: scene.id).isEmpty)
}

/// The user has renamed the folder and made another one with the old name.
@Test func asksIfTheFolderIsNotConfirmed() async throws {
    let scene = try await Scene { library in
        _ = try await library.folderService().refresh()
        try library.moveByHand("A", to: "New")
        try library.addFolder("A")
    }
    let model = ModelStub()
    #expect(try await scene.process(scene.library.parts(model: model)) == .review)
    try scene.expectReview([.folderUnavailable(scene.library.a.id)])
    #expect(model.requests.count == 1)
}

@Test func asksIfAFolderOnlyInICloudDoesNotCome() async throws {
    let scene = try await Scene()
    _ = try await scene.library.folderService().refresh()
    try scene.library.files.makePlaceholder(scene.library.url.appending(path: "A"))
    scene.library.files.failNextMoves(.notLocal, .notLocal, .notLocal)
    for attempt in 1...2 {
        guard case .failed(attempt, _) = try await scene.process() else { Issue.record(); return }
    }
    #expect(try await scene.process() == .review)
    #expect(try scene.document().reasons == [.folderUnavailable(scene.library.a.id)])
    #expect(try scene.library.store.journal(for: scene.id).map(\.state) == [.notMoved, .notMoved, .notMoved])
    #expect(!scene.library.files.state.withLock { $0.downloads }.isEmpty)
}

@Test func asksWhileARenameIsOpen() async throws {
    let scene = try await Scene()
    _ = try scene.library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: scene.library.b.id,
        source: .library(path: "B"), target: .library(path: "C"), fileID: 1, size: 0, sha256: nil, undoes: nil, state: .planned,
        createdAt: Date(), finishedAt: nil))
    #expect(try await scene.process() == .review)
    try scene.expectReview([.otherMoveUnfinished])
}

@Test func asksIfTheMoveFails() async throws {
    let scene = try await Scene()
    scene.library.files.failNextMoves(.noSpace)
    #expect(try await scene.process() == .review)
    #expect(try scene.document().reasons == [.moveFailed])
    #expect(try scene.library.store.journal(for: scene.id).map(\.state) == [.failed])
    #expect(scene.library.checksums() == scene.checksums)
}

// MARK: Waiting

@Test(arguments: [
    ClassifierProblem.notDownloaded, .notEnoughMemory, .unreachable, .notReady, .remoteModel, .modelLocationUnknown, .notChosen,
])
func waitsForTheModelWithoutReading(problem: ClassifierProblem) async throws {
    let scene = try await Scene(), model = ModelStub(), recognizer = PlainTextRecognizer()
    model.setProblem(problem)
    for _ in 1...5 {
        #expect(try await scene.process(scene.library.parts(recognizer: recognizer, model: model)) == .modelProblem(problem))
    }
    try scene.expectPending()
    #expect(model.requests.isEmpty && recognizer.names.isEmpty)
}

/// Another model can get the name between the check and the document.
@Test(arguments: [ClassifierProblem.remoteModel, .modelLocationUnknown, .notDownloaded])
func waitsIfTheModelRefusesTheDocument(problem: ClassifierProblem) async throws {
    let scene = try await Scene(), model = ModelStub { _ in throw ClassifierError.unavailable(problem) }
    for _ in 1...5 { #expect(try await scene.process(scene.library.parts(model: model)) == .modelProblem(problem)) }
    try scene.expectPending()
}

@Test func tellsICloudFromAnotherApp() async throws {
    let scene = try await Scene()
    scene.library.files.state.withLock { _ = $0.held.insert("Scan 1.pdf") }
    for _ in 1...5 { #expect(try await scene.process() == .heldByOtherApp) }
    let recognizer = PlainTextRecognizer { _, _ in throw TextRecognitionError.notLocal }
    scene.library.files.state.withLock { $0.held = [] }
    #expect(try await scene.process(scene.library.parts(recognizer: recognizer)) == .heldByOtherApp)
    try scene.library.files.makePlaceholder(scene.file)
    #expect(try await scene.process() == .onlyInICloud)
    try scene.expectPending()
}

@Test func aCancelledAttemptDoesNotCount() async throws {
    let scene = try await Scene(), started = AsyncStream.makeStream(of: Never.self)
    let recognizer = PlainTextRecognizer { _, _ in
        started.continuation.finish()
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
        // What a cancelled access to a file reports.
        throw TextRecognitionError.notLocal
    }
    let work = Task { try await scene.process(scene.library.parts(recognizer: recognizer)) }
    for await _ in started.stream {}
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    try scene.expectPending()
}

@Test func saysThatTheLibraryIsGone() async throws {
    let scene = try await Scene(), library = scene.library, away = library.root.appending(path: "away")
    let recognizer = PlainTextRecognizer { _, _ in
        try FileManager.default.moveItem(at: library.url, to: away)
        throw FileStoreError.notFound
    }
    await #expect(throws: FileStoreError.notFound) { try await scene.process(library.parts(recognizer: recognizer)) }
    try FileManager.default.moveItem(at: away, to: library.url)
    try scene.expectPending()
}

// MARK: Failures

private struct Unknown: Error, CustomStringConvertible { let description = "secret text of the document" }

/// Vision fails while the Mac is busy, and is right later.
@Test func triesAgainAfterAFailure() async throws {
    let scene = try await Scene()
    let recognizer = PlainTextRecognizer { _, number in if number < 3 { throw TextRecognitionError.failed } }
    for attempt in 1...2 {
        guard case .failed(attempt, _) = try await scene.process(scene.library.parts(recognizer: recognizer)) else { Issue.record(); return }
        #expect(try scene.document().state == .pending)
    }
    #expect(try await scene.process(scene.library.parts(recognizer: recognizer)) == .filed)
}

@Test func asksAfterTheThirdFailure() async throws {
    let failures: [(any Error, ReviewReason)] = [
        (TextRecognitionError.failed, .recognitionFailed), (Unknown(), .unexpectedError(String(describingWithoutContent: Unknown()))),
        (FileStoreError.other(EIO), .unexpectedError(String(describingWithoutContent: FileStoreError.other(EIO)))),
    ]
    for (error, reason) in failures {
        let scene = try await Scene(), parts = scene.library.parts(recognizer: PlainTextRecognizer { _, _ in throw error })
        for attempt in 1...2 {
            guard case .failed(attempt, let text) = try await scene.process(parts) else { Issue.record(); return }
            #expect(!text.contains("secret"))
        }
        #expect(try await scene.process(parts) == .review)
        try scene.expectReview([reason])
        #expect(!"\(reason)".contains("secret"))
    }
}

/// The server was there when it was asked, and is gone with this document.
@Test func asksIfADocumentAlwaysEndsTheModel() async throws {
    let scene = try await Scene(), model = ModelStub { _ in throw ClassifierError.unavailable(.unreachable) }
    for attempt in 1...2 {
        guard case .failed(attempt, _) = try await scene.process(scene.library.parts(model: model)) else { Issue.record(); return }
    }
    #expect(try await scene.process(scene.library.parts(model: model)) == .review)
    try scene.expectReview([.processingInterrupted])
}

/// The app ends three times during the work, so nothing but the counted attempts is left.
@Test func asksIfADocumentAlwaysEndsTheApp() async throws {
    let scene = try await Scene(), model = ModelStub(), recognizer = PlainTextRecognizer()
    for _ in 1...3 {
        let power = Power(), powered = PoweredStore(base: scene.library.store, power: power)
        let crashing = PlainTextRecognizer { _, _ in power.cut(); throw Power.Cut() }
        _ = try? await scene.process(scene.library.parts(store: powered, recognizer: crashing))
        #expect(try scene.document().state == .pending)
    }
    #expect(try await scene.process(scene.library.parts(recognizer: recognizer, model: model)) == .review)
    try scene.expectReview([.processingInterrupted])
    #expect(recognizer.names.isEmpty && model.requests.isEmpty)
}

@Test func aFullDiskIsNotTheFaultOfTheDocument() async throws {
    let scene = try await Scene()
    let parts = scene.library.parts(recognizer: PlainTextRecognizer { _, _ in throw StoreError.noSpace })
    for _ in 1...5 { await #expect(throws: StoreError.noSpace) { try await scene.process(parts) } }
    try scene.expectPending()
}
