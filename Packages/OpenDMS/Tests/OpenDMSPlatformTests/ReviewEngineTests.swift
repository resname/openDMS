import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// Decisions of the user while the engine runs.

/// The engine and the user share one library. Letters of this kind would be filed alone into `A`.
private struct Office {
    let library: TestLibrary
    let scene: EngineScene
    let review: ReviewService
    let store: SQLiteStore

    init(
        _ library: TestLibrary, files: (any FileStore)? = nil, recognizer: any TextRecognizer = PlainTextRecognizer(),
        model: any DocumentClassifier = ModelStub(), time: TestTime = TestTime(),
        settings: EngineSettings = EngineSettings(filingAlone: .on)
    ) {
        let parts = library.parts(files: files, recognizer: recognizer, model: model, time: time, settings: { settings })
        let scene = EngineScene(library, parts, time)
        (self.library, self.scene, store) = (library, scene, library.store)
        review = ReviewService(parts, storeChanged: { await scene.engine.storeChanged(after: $0) })
    }

    func add(_ name: String, _ number: Int = 1) async throws -> Document {
        try library.addFile("_Inbox/\(name)", letter(number))
        try await scene.look()
        return try scene.document(name)
    }
}

private let answer = letterMetadata(title: "Meins")
private let answeredName = letterName.replacing("Beitragsrechnung", with: "Meins")

enum Moment: CaseIterable, Sendable { case recognizing, asking, moving }

/// Whenever the decision comes, the document ends up where the user wants it.
@Test(arguments: Moment.allCases) func theUserWinsWhileTheEngineWorks(at moment: Moment) async throws {
    let library = try TestLibrary(), office = Mutex<Office?>(nil), decision = Mutex<Task<Document, any Error>?>(nil)
    try await library.confirmLetters(2)
    @Sendable func decide() throws -> Task<Document, any Error> {
        let office = try #require(office.withLock { $0 }), id = try office.scene.document("Scan 1.pdf").id
        return Task { try await office.review.confirm(id, Confirmation(folder: .existing(library.b.id), metadata: answer)) }
    }
    // Everything waits for the move, so nobody can wait for the decision there.
    let files = TestFiles(beforeMove: { source, _ in
        if moment == .moving, source.lastPathComponent == "Scan 1.pdf" { try decision.withLock { $0 = try decide() } }
    })
    let recognizer = PlainTextRecognizer { file, _ in
        if moment == .recognizing, file.lastPathComponent == "Scan 1.pdf" { _ = try await decide().value }
    }
    let model = ModelStub { _ in
        if moment == .asking { _ = try await decide().value }
        return letterAnswer()
    }
    let here = Office(library, files: files, recognizer: recognizer, model: model)
    office.withLock { $0 = here }
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    let before = library.checksums()
    try await here.scene.start()
    try await here.scene.advance(by: 5)
    _ = try await decision.withLock { $0 }?.value
    try await here.scene.look()

    let document = try here.scene.document("Scan 1.pdf")
    #expect(document.state == .filed && document.location == .folder(library.b.id, path: answeredName))
    #expect(document.metadata == answer)
    // In the last case, the app had filed it before.
    let moves = try here.store.journal(for: document.id)
    #expect(moves.map(\.trigger) == (moment == .moving ? [.user, .automatic] : [.user]))
    #expect(try here.store.confirmedFilings().first { $0.documentID == document.id }?.folderID == library.b.id)
    #expect(library.checksums() == before)
    try library.expectConsistentIndex(library.store, [document.id])
    office.withLock { $0 = nil }
}

@Test func leavesADocumentThatTheEngineWorksOn() async throws {
    let library = try TestLibrary(), office = Mutex<Office?>(nil)
    try await library.confirmLetters(2)
    let here = Office(library, model: ModelStub { _ in
        let office = try #require(office.withLock { $0 })
        try await office.review.leaveInInbox(office.scene.document("Scan 1.pdf").id)
        return letterAnswer()
    })
    office.withLock { $0 = here }
    try await here.scene.start()
    let document = try await here.add("Scan 1.pdf")
    #expect(document.state == .leftInInbox && document.location == .inbox(name: "Scan 1.pdf"))
    #expect(try here.store.journal(for: document.id).isEmpty)
    office.withLock { $0 = nil }
}

/// Also after a restart. It comes back when the user asks for it.
@Test func bringsALeftDocumentBackOnlyOnRequest() async throws {
    let library = try TestLibrary(), model = ModelStub(), time = TestTime(), office = Office(library, model: model, time: time)
    try await office.scene.start()
    let document = try await office.add("Scan 1.pdf")
    #expect(document.state == .review && model.requests.count == 1)
    try await office.review.leaveInInbox(document.id)
    for _ in 1...3 { try await office.scene.look() }
    await office.scene.engine.stop()

    let again = Office(library, model: model, time: time)
    try await again.scene.start()
    for _ in 1...3 { try await again.scene.advance(by: 600) }
    #expect(try again.scene.document("Scan 1.pdf").state == .leftInInbox && model.requests.count == 1)
    #expect(try await again.scene.engine.notices() == [])

    try await again.review.processAgain(document.id)
    try await again.scene.rest()
    #expect(try again.scene.document("Scan 1.pdf").state == .review && model.requests.count == 2)
}

/// Three failures lead to review. After that, the count starts anew, and nothing has to wait for an alarm.
@Test func processesAgainAfterTheLastAttempt() async throws {
    let library = try TestLibrary()
    let recognizer = PlainTextRecognizer { _, number in if number <= 4 { throw TextRecognitionError.failed } }
    let office = Office(library, recognizer: recognizer)
    try await office.scene.start()
    let id = try await office.add("Scan 1.pdf").id
    for _ in 1...7 { try await office.scene.advance(by: 60) }
    #expect(try office.scene.document("Scan 1.pdf").reasons == [.recognitionFailed] && recognizer.names.count == 3)
    try await office.review.processAgain(id)
    try await office.scene.rest()
    #expect(try office.scene.document("Scan 1.pdf").state == .pending && recognizer.names.count == 4)
    try await office.scene.advance(by: 60)
    #expect(try office.scene.document("Scan 1.pdf").reasons == [.firstOfItsKind] && recognizer.names.count == 5)
}

/// The app starts to file alone after 30 documents, and the last of them is confirmed while it runs.
@Test func startsToFileAloneAfterTheLastConfirmation() async throws {
    let library = try TestLibrary()
    try await library.confirmLetters(EngineSettings.neededDocuments - 1)
    let office = Office(library, settings: EngineSettings(filingAlone: .automatic, modelsThatPassed: [ModelStub().descriptor.id]))
    try await office.scene.start()
    let first = try await office.add("Scan 1.pdf", 1)
    #expect(first.reasons == [.needsConfirmation])
    _ = try await office.review.confirm(first.id, Confirmation(folder: .existing(library.a.id), metadata: try #require(first.metadata)))
    try await office.scene.rest()
    #expect(try await office.add("Scan 2.pdf", 2).state == .filed)
}

/// On the iPhone. Nobody has to confirm anything for that.
@Test func dropsDocumentsInReviewWhoseFileIsGone() async throws {
    let library = try TestLibrary(), office = Office(library)
    try await office.scene.start()
    for (number, name) in ["gone.pdf", "moved.pdf", "renamed.pdf"].enumerated() {
        #expect(try await office.add(name, number).state == .review)
    }
    try FileManager.default.removeItem(at: library.inbox.appending(path: "gone.pdf"))
    try library.moveByHand("_Inbox/moved.pdf", to: "B/by hand.pdf")
    try library.moveByHand("_Inbox/renamed.pdf", to: "_Inbox/other.pdf")
    try await office.scene.look()
    #expect(try office.scene.document("gone.pdf").state == .missing)
    let moved = try office.scene.document("moved.pdf")
    #expect(moved.state == .filed && moved.location == .folder(library.b.id, path: "by hand.pdf"))
    #expect(try office.store.documents(in: [.review]).map(\.location) == [.inbox(name: "other.pdf")])
    #expect(try office.store.decisions().isEmpty)
    #expect(try await office.scene.engine.notices() == [])
}

@Test func readsAChangedDocumentAgainAfterTheConfirmation() async throws {
    let library = try TestLibrary(), office = Office(library)
    try await office.scene.start()
    let id = try await office.add("Scan 1.pdf").id
    try Data(letter(2).utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    let confirmation = Confirmation(folder: .existing(library.b.id), metadata: answer)
    await #expect(throws: FilingError.contentChanged) { try await office.review.confirm(id, confirmation) }
    try await office.scene.rest()
    try await office.scene.advance(by: 5)
    #expect(try office.scene.document("Scan 1.pdf").state == .review && office.store.text(of: id).map(\.text) == [letter(2)])
    #expect(try await office.review.confirm(id, confirmation).folderID == library.b.id)
}

/// The new content would be filed alone into `A`. But the user has decided about this document.
@Test(arguments: [false, true]) func neverFilesAChangedDocumentAgainstTheUser(wasLeft: Bool) async throws {
    let library = try TestLibrary()
    try await library.confirmLetters(2)
    let office = Office(library)
    try await office.scene.start()
    try library.addFile("_Inbox/Scan 1.pdf", "nothing that fits")
    try await office.scene.look()
    let id = try office.scene.document("Scan 1.pdf").id
    if wasLeft { try await office.review.leaveInInbox(id) }
    try Data(letter().utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    let confirmation = Confirmation(folder: .existing(library.b.id), metadata: answer)
    await #expect(throws: FilingError.contentChanged) { try await office.review.confirm(id, confirmation) }
    for _ in 1...3 { try await office.scene.look() }
    let document = try office.scene.document("Scan 1.pdf")
    #expect(document.state == .review && document.reasons.contains(.returnedByUndo))
    #expect(try office.store.journal(for: id).isEmpty && office.store.text(of: id).map(\.text) == [letter()])
}

/// A name that is not allowed, while the model answers. The user corrects it a moment later, and the text is
/// there for the search all the same.
@Test func analyzesADocumentAfterAFailedConfirmation() async throws {
    let library = try TestLibrary(), office = Mutex<Office?>(nil)
    try await library.confirmLetters(2)
    let here = Office(library, model: ModelStub { _ in
        let office = try #require(office.withLock { $0 }), id = try office.scene.document("Scan 1.pdf").id
        let typo = Confirmation(folder: .new(name: ".."), metadata: answer)
        await #expect(throws: ReviewError.folderNameInvalid) { try await office.review.confirm(id, typo) }
        return letterAnswer()
    })
    office.withLock { $0 = here }
    try await here.scene.start()
    _ = try await here.add("Scan 1.pdf")
    for _ in 1...2 { try await here.scene.look() }
    let document = try here.scene.document("Scan 1.pdf")
    #expect(document.state == .review && document.reasons.contains(.returnedByUndo))
    #expect(try here.store.text(of: document.id).map(\.text) == [letter()])
    office.withLock { $0 = nil }
}

/// Otherwise the app would say forever that a later scan of the same letter is there already.
@Test func followsDocumentsThatWereLeft() async throws {
    let library = try TestLibrary(), office = Office(library)
    try await office.scene.start()
    for (number, name) in ["gone.pdf", "moved.pdf", "renamed.pdf"].enumerated() {
        try await office.review.leaveInInbox(office.add(name, number).id)
    }
    try FileManager.default.removeItem(at: library.inbox.appending(path: "gone.pdf"))
    try library.moveByHand("_Inbox/moved.pdf", to: "B/by hand.pdf")
    try library.moveByHand("_Inbox/renamed.pdf", to: "_Inbox/other.pdf")
    try await office.scene.look()
    #expect(try office.scene.document("gone.pdf").state == .missing)
    #expect(try office.scene.document("moved.pdf").state == .filed)
    #expect(try office.scene.document("moved.pdf").location == .folder(library.b.id, path: "by hand.pdf"))
    #expect(try office.scene.document("renamed.pdf").state == .leftInInbox)
    #expect(try office.scene.document("renamed.pdf").location == .inbox(name: "other.pdf"))
    // Exactly the same content is the document that was gone, not a second one.
    let gone = try office.scene.document("gone.pdf").id
    try library.addFile("_Inbox/again.pdf", letter(0))
    try await office.scene.look()
    let again = try office.scene.document("gone.pdf")
    #expect(again.id == gone && again.location == .inbox(name: "again.pdf") && again.state == .review)
    #expect(!again.reasons.contains { if case .duplicate = $0 { true } else { false } })
    #expect(try office.store.documents(in: Set(DocumentState.allCases)).count == 3)
}

/// The app never looks there, and it is not the library either, wherever the inbox is.
@Test(arguments: [true, false], [true, false])
func aFileInASubfolderOfTheInboxIsMissing(inboxInside: Bool, isLeft: Bool) async throws {
    let library = try TestLibrary(inboxInside: inboxInside), office = Office(library)
    try await office.scene.start()
    let file = library.inbox.appending(path: "Scan 1.pdf"), folder = library.inbox.appending(path: "Sub")
    try Data(letter().utf8).write(to: file)
    try await office.scene.look()
    let id = try office.scene.document("Scan 1.pdf").id
    if isLeft { try await office.review.leaveInInbox(id) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.moveItem(at: file, to: folder.appending(path: "Scan 1.pdf"))
    try await office.scene.look()
    #expect(try office.scene.document("Scan 1.pdf").state == .missing)
    try FileManager.default.moveItem(at: folder.appending(path: "Scan 1.pdf"), to: file)
    try await office.scene.look()
    let back = try office.scene.document("Scan 1.pdf")
    #expect(back.id == id && back.state == .review && (!isLeft || back.reasons.contains(.returnedByUndo)))
}

/// Otherwise nobody would hear of the first one again: its name is there, but the file is the second document.
@Test(arguments: ["B/by hand.pdf", "_Inbox/Sub/Scan 1.pdf", ".Trash/Scan 1.pdf"], [DocumentState.pending, .review, .leftInInbox])
func noticesThatAnotherDocumentHasItsName(target: String, state: DocumentState) async throws {
    let library = try TestLibrary(), time = TestTime(), isSaving = Mutex(state == .pending)
    let parts = library.parts(time: time, conditions: { MachineConditions(lowPowerMode: isSaving.withLock { $0 }, isHot: false) })
    let scene = EngineScene(library, parts, time), review = ReviewService(parts, storeChanged: { _ in })
    for folder in ["_Inbox/Sub", ".Trash"] { try library.addFolder(folder) }
    try await scene.start()
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.look()
    if state == .leftInInbox { for number in 1...2 { try await review.leaveInInbox(scene.document("Scan \(number).pdf").id) } }
    #expect(try scene.document("Scan 1.pdf").state == state && scene.document("Scan 2.pdf").state == state)

    try library.moveByHand("_Inbox/Scan 1.pdf", to: target)
    try library.moveByHand("_Inbox/Scan 2.pdf", to: "_Inbox/Scan 1.pdf")
    try await scene.look()
    let first = try scene.document("Scan 1.pdf"), second = try scene.document("Scan 2.pdf")
    if target.hasPrefix("B") {
        #expect(first.state == .filed && first.location == .folder(library.b.id, path: "by hand.pdf"))
    } else {
        #expect(first.state == .missing)
    }
    #expect(second.state == state && second.location == .inbox(name: "Scan 1.pdf"))
}

/// A file that belongs to nobody can be a new version of the document.
@Test func aFileOfNobodyWithItsNameKeepsTheDocument() async throws {
    let library = try TestLibrary(), office = Office(library)
    try await office.scene.start()
    let id = try await office.add("Scan 1.pdf").id
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "B/by hand.pdf")
    try library.addFile("_Inbox/Scan 1.pdf", "still arriving")
    await office.scene.engine.triggered(.fileEvent)
    try await office.scene.rest()
    let document = try #require(try office.store.document(id))
    #expect(document.state == .review && document.location == .inbox(name: "Scan 1.pdf"))
}
