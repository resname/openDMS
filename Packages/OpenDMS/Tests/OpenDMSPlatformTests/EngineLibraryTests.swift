import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// What the engine does for the documents that are in the library already.

private let hour: TimeInterval = 60 * 60

@Test func noticesWhatTheUserDoesInTheLibrary() async throws {
    let library = try TestLibrary(), scene = library.scene()
    let ids = try await [library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed),
                         library.addDocument(at: .folder(library.a.id, path: "y.pdf"), content: letter(2), state: .filed)]
    try library.moveByHand("A/x.pdf", to: "B/x.pdf")
    try await scene.start()
    #expect(try library.store.document(ids[0])?.location == .folder(library.b.id, path: "x.pdf"))

    try library.moveByHand("A/y.pdf", to: "B/y.pdf")
    try await scene.advance(by: hour - 60)
    #expect(try library.store.document(ids[1])?.location == .folder(library.a.id, path: "y.pdf"))
    try await scene.advance(by: 60)
    try library.expectConsistentIndex(library.store, ids)
}

/// Only a scan knows what to do with it.
@Test func findsADocumentThatWasPutBackIntoTheInbox() async throws {
    let library = try TestLibrary(), scene = library.scene()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    try await scene.start()
    try library.moveByHand("A/x.pdf", to: "_Inbox/x.pdf")
    try await scene.look()
    let document = try #require(try library.store.document(id))
    #expect(document.state == .review && document.location == .inbox(name: "x.pdf"))
    #expect(document.reasons.contains(.returnedByUndo))
}

/// For the search. New letters go first, and the text never costs a question to the model.
@Test func readsTheTextsOfTheLibraryOneByOne() async throws {
    let library = try TestLibrary(), recognizer = PlainTextRecognizer(), model = ModelStub()
    let scene = library.scene(recognizer: recognizer, model: model)
    var ids: [DocumentID] = []
    for number in 1...7 {
        ids.append(try await library.addDocument(
            at: .folder(library.a.id, path: "\(number).pdf"), content: letter(number), state: .filed))
    }
    try library.addFile("_Inbox/Scan 1.pdf", letter(9))
    try await scene.start()
    try await scene.advance(by: 5)
    for (number, id) in ids.enumerated() { #expect(try library.store.text(of: id).map(\.text) == [letter(number + 1)]) }
    #expect(recognizer.names.count == 8 && model.requests.count == 1)
    try await scene.advance(by: hour)
    #expect(recognizer.names.count == 8)

    // An edited one is read again.
    try Data(letter(77).utf8).write(to: library.url.appending(path: "A/3.pdf"))
    try await scene.advance(by: hour)
    #expect(try library.store.text(of: ids[2]).map(\.text) == [letter(77)])
    #expect(recognizer.names.count == 9 && model.requests.count == 1)
}

@Test func aNewLetterGoesBeforeTheTextsOfTheLibrary() async throws {
    let library = try TestLibrary(), scene = Mutex<EngineScene?>(nil)
    let recognizer = PlainTextRecognizer { _, number in
        guard number == 1 else { return }
        try library.addFile("_Inbox/Scan 1.pdf", letter(9))
        let scene = try #require(scene.withLock { $0 })
        scene.time.advance(by: 5)
        await scene.engine.triggered(.fileEvent)
        scene.time.advance(by: 5)
    }
    let here = library.scene(recognizer: recognizer)
    scene.withLock { $0 = here }
    for number in 1...4 {
        _ = try await library.addDocument(at: .folder(library.a.id, path: "\(number).pdf"), content: letter(number), state: .filed)
    }
    try await here.start()
    try await here.advance(by: 5)
    #expect(recognizer.names.sorted() == ["1.pdf", "2.pdf", "3.pdf", "4.pdf", "Scan 1.pdf"])
    scene.withLock { $0 = nil }
}

@Test func readsNoTextsWithoutPower() async throws {
    let library = try TestLibrary(), isSaving = Mutex(true), recognizer = PlainTextRecognizer()
    let scene = library.scene(
        recognizer: recognizer, conditions: { MachineConditions(lowPowerMode: isSaving.withLock { $0 }, isHot: false) })
    _ = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    try await scene.start()
    // No letter waits, so the user need not know.
    #expect(recognizer.names.isEmpty)
    #expect(await scene.status == .idle)
    isSaving.withLock { $0 = false }
    try await scene.advance(by: 60)
    #expect(recognizer.names == ["x.pdf"])
}

/// Text and model never need their memory at the same time.
@Test func freesTheModelBeforeATextOfTheLibrary() async throws {
    let library = try TestLibrary(), unloads = Mutex(0), before = Mutex<[Int]>([])
    let recognizer = PlainTextRecognizer { _, _ in before.withLock { $0.append(unloads.withLock { $0 }) } }
    let scene = library.scene(
        recognizer: recognizer, model: ModelStub(unloading: { unloads.withLock { $0 += 1 } }), memory: 8 << 30)
    _ = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    try await scene.start()
    #expect(before.withLock { $0 } == [1])
}

/// The letters in the inbox must not wait for it.
@Test func aTextOfTheLibraryThatNeverEndsBlocksNothing() async throws {
    let library = try TestLibrary(), gate = Gate()
    let recognizer = PlainTextRecognizer { file, _ in if file.lastPathComponent == "x.pdf" { await gate.wait() } }
    let scene = library.scene(recognizer: recognizer)
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    await scene.engine.start()
    try await until("the text is read") { recognizer.names == ["x.pdf"] }
    try library.addFile("_Inbox/Scan 1.pdf", letter(2))
    for _ in 1...2 {
        try await until("somebody looks at the clock") { await scene.time.clock.sleepers > scene.engine.numberOfAlarms }
        scene.time.advance(by: 30 * 60)
        try await Task.sleep(for: .milliseconds(30))
    }
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").state == .review)
    #expect(try await scene.engine.notices() == [.workNeverEnds(id)])
    for _ in 1...3 { try await scene.advance(by: hour) }
    #expect(recognizer.names.filter { $0 == "x.pdf" }.count == 1)
    gate.open()
    try await until("the call is over") { try await scene.engine.notices() == [] }
    try await scene.rest()
    await scene.engine.stop()
}

/// Otherwise the app would end at every start.
@Test func neverReadsAFileAgainThatHasEndedTheAppThreeTimes() async throws {
    let desk = try ReviewDesk(), library = desk.library, recognizer = PlainTextRecognizer()
    let parts = library.parts(recognizer: recognizer)
    let librarian = Librarian(
        files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer, recognizer: recognizer, clock: library.tick)
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let url = library.url.appending(path: "A/x.pdf"), file = try #require(try library.files.entry(at: url))
    for _ in 1...3 { _ = try desk.store.countOpening(of: file) }
    #expect(try await librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 0, unread: 1, last: id))
    #expect(recognizer.names.isEmpty)

    // Another content can be read.
    try Data("another letter".utf8).write(to: url)
    _ = try await librarian.compare()
    #expect(try await librarian.readTexts(after: nil, atMost: 9).read == 1)
    #expect(try desk.store.openings(of: try #require(try library.files.entry(at: url))) == 0)
}

/// Two files with new IDs and exchanged names. The user need not wait for the next hour.
@Test func comparesAfterTheFileOfAnotherDocument() async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), scene = library.scene()
    let review = ReviewService(desk.parts) { await scene.engine.storeChanged(after: $0) }
    let ids = try await [library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed),
                         library.addDocument(at: .folder(library.b.id, path: "y.pdf"), content: letter(2), state: .filed)]
    for id in ids { try desk.change(id) { $0.metadata = letterMetadata() } }
    try await scene.start()
    try desk.exchange("A/x.pdf", "B/y.pdf")
    let decision = Confirmation(folder: .existing(library.b.id), metadata: letterMetadata(title: "Neu"))
    await #expect(throws: FilingError.fileOfAnotherDocument) { try await review.correct(ids[0], decision) }
    try await scene.rest()
    try library.expectConsistentIndex(library.store, ids)
    #expect(try await review.correct(ids[0], decision).metadata?.title == "Neu")
    try library.expectConsistentIndex(library.store, ids)
}

@Test func saysWhatNobodyCouldCheck() async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), scene = library.scene()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    try await scene.start()
    #expect(await scene.engine.uncheckedDocuments.isEmpty)
    // It has another ID, and another app keeps it, so it could be anything.
    try library.moveByHand("A/x.pdf", to: "B/1.pdf")
    try desk.renew("B/1.pdf")
    library.files.state.withLock { _ = $0.held.insert("1.pdf") }
    try await scene.advance(by: hour)
    #expect(await scene.engine.uncheckedDocuments == [id])
    library.files.state.withLock { $0.held = [] }
    try await scene.advance(by: hour)
    #expect(await scene.engine.uncheckedDocuments.isEmpty)
    try library.expectConsistentIndex(library.store, [id])
}

/// Ending the app is no crash. Otherwise three times would be enough, and nobody would read the file again.
@Test func quittingWhileATextIsReadCountsAsNoCrash() async throws {
    let library = try TestLibrary(), gate = Gate(), recognizer = PlainTextRecognizer { _, _ in await gate.wait() }
    let scene = library.scene(recognizer: recognizer)
    _ = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let file = try #require(try library.files.entry(at: library.url.appending(path: "A/x.pdf")))
    await scene.engine.start()
    try await until("the text is read") { recognizer.names == ["x.pdf"] }
    #expect(try library.store.openings(of: file) == 1)
    // Nobody waits for the end of it, because the app ends before.
    let end = Task { await scene.engine.stop() }
    try await until("the count is taken back") { try library.store.openings(of: file) == 0 }
    #expect(recognizer.names == ["x.pdf"])
    gate.open()
    await end.value
    #expect(try library.store.openings(of: file) == 0)
}

private struct UnknownProblem: Error {}

/// The real recognizer has no such error. One mistake there must not keep all other texts from the search.
@Test func oneTextWithAnUnknownProblemHoldsUpNoOther() async throws {
    let library = try TestLibrary()
    let recognizer = PlainTextRecognizer { file, _ in if file.lastPathComponent == "1.pdf" { throw UnknownProblem() } }
    let scene = library.scene(recognizer: recognizer)
    var ids: [DocumentID] = []
    for number in 1...3 {
        ids.append(try await library.addDocument(
            at: .folder(library.a.id, path: "\(number).pdf"), content: letter(number), state: .filed))
    }
    try await scene.start()
    #expect(recognizer.names == ["1.pdf", "2.pdf", "3.pdf"])
    #expect(try ids.map { try library.store.text(of: $0).isEmpty } == [true, false, false])
    // And it gets another chance, but not at once.
    try await scene.advance(by: hour)
    #expect(recognizer.names == ["1.pdf", "2.pdf", "3.pdf", "1.pdf"])
}

/// The user has just settled it, so the app must not go on showing it.
@Test func aSettledDocumentIsNotUncheckedAnymore() async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), scene = library.scene()
    let review = ReviewService(desk.parts) { await scene.engine.storeChanged(after: $0) }
    var ids: [DocumentID] = []
    for number in 1...2 {
        let id = try await library.addDocument(at: .folder(library.a.id, path: "\(number).pdf"), content: letter(number), state: .filed)
        try desk.change(id) { $0.metadata = letterMetadata() }
        ids.append(id)
    }
    try await scene.start()
    for number in 1...2 { try Data(letter(number + 5).utf8).write(to: library.url.appending(path: "A/\(number).pdf")) }
    library.files.state.withLock { $0.held = ["1.pdf", "2.pdf"] }
    try await scene.advance(by: hour)
    #expect(await scene.engine.uncheckedDocuments == ids)
    library.files.state.withLock { $0.held = ["2.pdf"] }
    _ = try await review.correct(ids[0], Confirmation(folder: .existing(library.b.id), metadata: letterMetadata()))
    try await scene.rest()
    #expect(await scene.engine.uncheckedDocuments == [ids[1]])
    #expect(try library.store.text(of: ids[0]).map(\.text) == [letter(6)])
}

/// Somebody saves a letter that the app has just filed alone. Whenever that happens, the search finds the new
/// content in the end, or the user is asked.
@Test(arguments: 0...24, [false, true])
func readsALetterAgainThatWasEditedRightAfterItsMove(access: Int, intoNewFile: Bool) async throws {
    let library = try TestLibrary(), left = Mutex<Int?>(nil), edited = Mutex<URL?>(nil)
    try await library.confirmLetters(2)
    let files = HookedFiles(library.files, after: { call in
        let isNow = left.withLock { left in
            if call.name == .move { left = access } else if let now = left { left = now - 1 }
            return left == 0
        }
        guard isNow else { return }
        let paths = library.paths().filter { !$0.hasPrefix("_Inbox") && !$0.contains("confirmed") && $0.hasSuffix(".pdf") }
        guard let path = paths.first else { return }
        let url = library.url.appending(path: path)
        try Data(letter(77).utf8).write(to: url, options: intoNewFile ? .atomic : [])
        edited.withLock { $0 = url }
    })
    let scene = library.scene(files: files)
    try library.addFile("_Inbox/Scan 1.pdf", letter(11))
    try await scene.start()
    try await scene.advance(by: 5)
    for _ in 1...3 { try await scene.advance(by: hour) }
    try #require(edited.withLock { $0 } != nil, "There were fewer accesses, so this case tests nothing")
    let document = try scene.document("Scan 1.pdf")
    if access == 0, intoNewFile {
        // Nobody knows whether this is the file that was moved, so the user has to say it.
        #expect(document.state == .review && document.reasons == [.fileReplaced])
    } else {
        #expect(document.state == .filed)
        #expect(try library.store.text(of: document.id).map(\.text) == [letter(77)])
    }
}
