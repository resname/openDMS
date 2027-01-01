import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// One test for each row of the table of errors in section 10 of the design, as far as it concerns the
/// engine. That a placeholder is shown after 10 minutes is in `EngineNoticeTests`.

// MARK: Files

/// No internet connection: what is on the Mac is processed, the rest waits.
@Test func processesWhatIsOnTheMac() async throws {
    let library = try TestLibrary(), scene = library.scene()
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try library.files.makePlaceholder(library.inbox.appending(path: "Scan 1.pdf"))
    try await scene.start()
    for _ in 1...2 { try await scene.advance(by: 10) }
    #expect(try scene.document("Scan 2.pdf").state == .review)
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).count == 1)
    #expect(library.files.state.withLock { $0.downloads.map(\.lastPathComponent) } == ["Scan 1.pdf"])
}

@Test func dropsAFileThatDisappearsWhileItIsRead() async throws {
    let library = try TestLibrary(), events = Mutex<[EngineEvent]>([]), model = ModelStub()
    let recognizer = PlainTextRecognizer { file, _ in
        guard file.lastPathComponent == "gone.pdf" else { return }
        try FileManager.default.moveItem(at: file, to: library.root.appending(path: "away.pdf"))
        throw FileStoreError.notFound
    }
    let scene = library.scene(recognizer: recognizer, model: model, log: { event in events.withLock { $0.append(event) } })
    try library.addFile("_Inbox/gone.pdf", letter(1))
    try library.addFile("_Inbox/other.pdf", letter(2))
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("gone.pdf").state == .missing && scene.document("other.pdf").state == .review)
    #expect(model.requests.count == 1)
    #expect(try await scene.engine.notices() == [])
    #expect(await scene.status == .idle)
    #expect(!events.withLock { $0 }.contains { if case .failed = $0 { true } else { false } })
}

/// The model has answered for the old content, which would have been filed alone.
@Test(arguments: [false, true])
func startsOverIfAFileChanges(atomically: Bool) async throws {
    let library = try TestLibrary(), edits = Mutex(0), file = library.inbox.appending(path: "Scan 1.pdf")
    try await library.confirmLetters(2)
    let model = ModelStub { _ in
        if edits.withLock({ $0 += 1; return $0 }) == 1 {
            try Data(letter(99).utf8).write(to: file, options: atomically ? .atomic : [])
        }
        return letterAnswer()
    }
    let scene = library.scene(model: model)
    try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("Scan 1.pdf").state == .pending)
    try await scene.advance(by: 5)
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .filed && model.requests.count == 2)
    #expect(model.requests.last?.documentText.contains("1099") == true)
    #expect(try library.store.text(of: document.id).map(\.text) == [letter(99)])
    try library.expectConsistentIndex(library.store, [document.id])
}

/// An app that saves all the time must not keep the model busy all the time.
@Test func doesNotReadAFileThatAlwaysChangesAllTheTime() async throws {
    let library = try TestLibrary(), file = library.inbox.appending(path: "a.pdf"), time = TestTime(), number = Mutex(100)
    let model = ModelStub { request in
        // It looks complete and unchanged until somebody has read it.
        if !request.documentText.contains("1002") { try Data(letter(number.withLock { $0 += 1; return $0 }).utf8).write(to: file) }
        return letterAnswer()
    }
    let scene = library.scene(model: model, time: time)
    try library.addFile("_Inbox/a.pdf", letter(1))
    try library.addFile("_Inbox/b.pdf", letter(2))
    try await scene.start()
    for _ in 1...120 { try await scene.advance(by: 30) }
    #expect(try scene.document("b.pdf").state == .review && scene.document("a.pdf").state == .pending)
    // One for the other document. Then at once, and after 1, 5 and 30 minutes.
    #expect((4...7).contains(model.requests.count))
    #expect(try await scene.engine.notices().count == 1)
}

@Test(arguments: [(TextRecognitionError.damaged, ReviewReason.damaged), (.passwordProtected, .passwordProtected)])
func showsAFileThatCannotBeRead(error: TextRecognitionError, reason: ReviewReason) async throws {
    let library = try TestLibrary(), scene = library.scene(recognizer: PlainTextRecognizer { _, _ in throw error })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    for _ in 1...5 { try await scene.advance(by: 600) }
    #expect(try scene.document("Scan 1.pdf").state == .review && scene.document("Scan 1.pdf").reasons == [reason])
}

// MARK: Model

@Test(arguments: [ClassifierProblem.notDownloaded, .notEnoughMemory, .appleIntelligenceOff, .notReady, .notChosen])
func waitsForAMissingModel(problem: ClassifierProblem) async throws {
    let library = try TestLibrary(), model = ModelStub(), recognizer = PlainTextRecognizer()
    let scene = library.scene(recognizer: recognizer, model: model)
    model.setProblem(problem)
    for number in 1...3 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.start()
    for _ in 1...20 { try await scene.advance(by: 60) }
    #expect(try library.store.documents(in: [.pending]).count == 3 && library.store.documents(in: [.review]).isEmpty)
    #expect(await scene.status == .modelProblem(problem))
    #expect(model.requests.isEmpty && recognizer.names.isEmpty && model.checks < 8)
    // It works again, and nobody says so.
    model.setProblem(nil)
    try await scene.advance(by: 5 * 60)
    #expect(try library.store.documents(in: [.review]).count == 3)
    #expect(await scene.status == .idle)
}

@Test(arguments: [ClassifierProblem.remoteModel, .modelLocationUnknown])
func neverSendsTextToAModelElsewhere(problem: ClassifierProblem) async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    model.setProblem(problem)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    for _ in 1...10 { try await scene.advance(by: 3600) }
    await scene.engine.processNow()
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == .pending)
    #expect(await scene.status == .modelProblem(problem))
    #expect(model.requests.isEmpty)
}

@Test func asksIfTheModelRefusesAnAnswer() async throws {
    let library = try TestLibrary(), scene = library.scene(model: ModelStub { _ in throw ClassifierError.refused })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("Scan 1.pdf").reasons == [.modelRefused])
}

@Test func asksAnUnreachableServerLessAndLessOften() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    model.setProblem(.unreachable)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(model.checks == 1)
    var pauses: [Int] = [], minutes = 0
    while pauses.count < 5, minutes < 300 {
        let before = model.checks
        try await scene.advance(by: 60)
        minutes += 1
        if model.checks > before {
            #expect(model.checks == before + 1)
            pauses.append(minutes)
            minutes = 0
        }
    }
    #expect(pauses == [1, 5, 30, 60, 60])
    #expect(await scene.status == .modelProblem(.unreachable))
    model.setProblem(nil)
    await scene.engine.processNow()
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == .review)
}

// MARK: Folders

/// Only filing into this folder stops.
@Test func filesIntoTheOtherFolders() async throws {
    let library = try TestLibrary()
    try await library.confirmLetters(2)
    for number in 1...2 {
        let id = try await library.addDocument(at: .inbox(name: "bill \(number).pdf"))
        var document = try #require(try library.store.document(id))
        document.metadata = DocumentMetadata(
            documentType: "Kaufvertrag", sender: "Musterhaus Versicherung AG", date: nil, referenceYear: nil, title: "x", tags: [])
        try library.store.save(document)
        try library.store.save(Decision(
            documentID: id, folderID: library.b.id, metadata: document.metadata!, folderCorrect: true, dateCorrect: true,
            senderCorrect: true, decidedAt: Date()))
        _ = try await library.services().filer.move(
            id, to: library.b.id, subfolder: nil, name: "bill \(number).pdf", kind: .filing, trigger: .user)
    }
    let model = ModelStub { request in
        guard request.documentText.contains("1002") else { return letterAnswer() }
        var answer = letterAnswer(folder: "B")
        answer.documentType = "Kaufvertrag"
        return answer
    }
    let scene = library.scene(model: model)
    try await scene.start()
    // Later than the comparison, which would call its documents missing. They would not count as examples then.
    try FileManager.default.moveItem(at: library.url.appending(path: "A"), to: library.root.appending(path: "A"))
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").reasons == [.folderUnavailable(library.a.id)])
    #expect(try scene.document("Scan 2.pdf").folderID == library.b.id)
    await scene.engine.storeChanged()
    try await scene.rest()
    #expect(try await scene.engine.notices() == [.folderMissing(library.a.id)])
}

@Test(arguments: ["library", "_Inbox"])
func pausesWithoutLibraryOrInbox(missing: String) async throws {
    let library = try TestLibrary(inboxInside: false), scene = library.scene(alone: { false })
    let folder = library.root.appending(path: missing), away = library.root.appending(path: "away")
    func addFile(_ number: Int) throws {
        try Data(letter(number).utf8).write(to: library.inbox.appending(path: "Scan \(number).pdf"))
    }
    try addFile(1)
    try await scene.start()
    try await scene.advance(by: 5)
    try addFile(2)
    try await scene.look()
    let before = try library.store.documents(in: Set(DocumentState.allCases))
    try FileManager.default.moveItem(at: folder, to: away)
    for _ in 1...3 { try await scene.look() }
    for _ in 1...60 { try await scene.advance(by: 60) }
    #expect(await scene.status == .accessLost)
    #expect(try library.store.documents(in: Set(DocumentState.allCases)) == before)

    try FileManager.default.moveItem(at: away, to: folder)
    try addFile(3)
    try await scene.advance(by: 60)
    try await scene.advance(by: 5)
    #expect(await scene.status == .idle)
    #expect(try library.store.documents(in: [.review]).count == 3)
}

/// A library on a disk that is not there when the app starts.
@Test func keepsInterruptedMovesWithoutTheLibrary() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(), scene = library.scene()
    let entry = try library.plan(id, to: .folder(library.a.id, path: "a.pdf"))
    let away = library.root.appending(path: "away")
    try FileManager.default.moveItem(at: library.url, to: away)
    try await scene.start()
    #expect(await scene.status == .accessLost)
    #expect(try library.state(of: entry) == .planned)
    try FileManager.default.moveItem(at: away, to: library.url)
    try await scene.advance(by: 60)
    #expect(try library.store.document(id)?.state == .filed)
}

// MARK: Disk and database

@Test func asksIfThereIsNoSpaceForTheMove() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    library.files.failNextMoves(.noSpace)
    let before = library.checksums()
    try await scene.start()
    try await scene.advance(by: 5)
    let document = try scene.document("Scan 1.pdf")
    #expect(document.reasons == [.moveFailed] && document.location == .inbox(name: "Scan 1.pdf"))
    #expect(try library.store.journal(for: document.id).map(\.state) == [.failed])
    #expect(library.checksums() == before)
}

@Test(arguments: [
    (StoreError.noSpace, EngineStatus.diskFull), (.unavailable(5), .databaseUnavailable), (.unavailable(14), .databaseUnavailable),
])
func waitsUntilTheDatabaseWorks(error: StoreError, status: EngineStatus) async throws {
    let library = try TestLibrary(), power = Power(), model = ModelStub()
    let scene = library.scene(store: PoweredStore(base: library.store, power: power), model: model)
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.start()
    power.fail(with: error)
    try await scene.advance(by: 5)
    #expect(await scene.status == status)
    for _ in 1...10 { try await scene.advance(by: 60) }
    #expect(await scene.status == status)
    #expect(model.requests.isEmpty)
    power.fail(with: nil)
    for _ in 1...4 { try await scene.advance(by: 600) }
    #expect(await scene.status == .idle)
    #expect(try library.store.documents(in: [.review]).count == 2)
}

/// Recovery cannot close an entry. Only with a full disk does that concern the other documents as well.
@Test(arguments: [(StoreError.noSpace, EngineStatus.diskFull), (.refused(19), .idle)])
func goesOnWithAnEntryThatCannotBeClosed(error: StoreError, status: EngineStatus) async throws {
    let library = try TestLibrary(), id = try await library.addDocument(at: .inbox(name: "a.pdf"))
    let entry = try library.plan(id, to: .folder(library.a.id, path: "a.pdf"))
    try library.moveByHand("_Inbox/a.pdf", to: "A/a.pdf")
    let store = PoweredStore(base: library.store, power: Power(), refusedState: .done, refusal: error)
    let scene = library.scene(store: store, alone: { false })
    try library.addFile("_Inbox/b.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(await scene.status == status)
    #expect(try library.state(of: entry) == .planned)
    #expect(try library.store.documents(in: [.review]).contains { $0.originalName == "b.pdf" } == (status == .idle))
    #expect(try await scene.engine.notices() == [.moveUnfinished(entry)])
}

@Test func stopsWithADamagedDatabase() async throws {
    let library = try TestLibrary(), power = Power()
    let scene = library.scene(store: PoweredStore(base: library.store, power: power))
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    let before = library.checksums()
    try await scene.start()
    power.fail(with: StoreError.damaged)
    try await scene.advance(by: 5)
    #expect(await scene.status == .databaseDamaged)
    #expect(scene.time.clock.sleepers == 0 && library.checksums() == before)
}

// MARK: One document must not stop the others

private struct Unknown: Error, CustomStringConvertible { let description = "Musterhaus" }

@Test func goesOnWithTheOthersAfterAnUnknownError() async throws {
    let library = try TestLibrary(), events = Mutex<[EngineEvent]>([])
    let recognizer = PlainTextRecognizer { file, _ in if file.lastPathComponent == "a.pdf" { throw Unknown() } }
    let scene = library.scene(recognizer: recognizer, log: { event in events.withLock { $0.append(event) } })
    for (number, name) in ["a", "b", "c"].enumerated() { try library.addFile("_Inbox/\(name).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try library.store.documents(in: [.review]).map(\.originalName) == ["b.pdf", "c.pdf"])
    for _ in 1...7 { try await scene.advance(by: 60) }
    let document = try scene.document("a.pdf")
    guard case .unexpectedError = document.reasons.first else { Issue.record("\(document.reasons)"); return }
    #expect(document.state == .review && recognizer.names.filter { $0 == "a.pdf" }.count == 3)
    // Nothing of a document gets into the log.
    for text in events.withLock({ $0 }).map(EngineLog.text) + ["\(document.reasons)"] {
        #expect(!text.contains("Musterhaus") && !text.contains(".pdf"))
    }
}

/// Only this file, so library and inbox are still there.
@Test func goesOnWithTheOthersIfOneFileCannotBeAccessed() async throws {
    let library = try TestLibrary()
    let recognizer = PlainTextRecognizer { file, _ in
        guard file.lastPathComponent == "a.pdf" else { return }
        library.files.state.withLock { $0.unreadable = ["a.pdf"] }
        throw FileStoreError.accessLost
    }
    let scene = library.scene(recognizer: recognizer)
    for (number, name) in ["a", "b"].enumerated() { try library.addFile("_Inbox/\(name).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(await scene.status == .idle)
    #expect(try scene.document("b.pdf").state == .review && scene.document("a.pdf").state == .pending)
}

/// Each of these files costs 30 seconds, and then it is the turn of the first one again.
@Test func givesTheOthersATurnWhileAppsKeepManyFiles() async throws {
    let library = try TestLibrary(), time = TestTime(), held = ["a.pdf", "b.pdf", "c.pdf"], turns = Mutex(0)
    library.files.state.withLock { $0.held = Set(held) }
    let files = HookedFiles(library.files, before: { call in
        // In the end, the test has to come to rest.
        guard call.name == .sha256, held.contains(call.url.lastPathComponent), turns.withLock({ $0 += 1; return $0 }) < 30 else { return }
        time.advance(by: 30)
    })
    let recognizer = PlainTextRecognizer { file, _ in
        if file.lastPathComponent == "d.pdf" { #expect(turns.withLock { $0 } < 7) }
    }
    let scene = library.scene(files: files, recognizer: recognizer, time: time)
    for (number, name) in (held + ["d.pdf"]).enumerated() { try library.addFile("_Inbox/\(name)", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("d.pdf").state == .review && recognizer.names == ["d.pdf"])
}

/// The app is started again after each crash, and the other documents get their turn.
@Test func doesNotCrashForEverWithOneDocument() async throws {
    let library = try TestLibrary(), recognizer = PlainTextRecognizer(), time = TestTime()
    try library.addFile("_Inbox/a.pdf", letter(1))
    try library.addFile("_Inbox/b.pdf", letter(2))
    for _ in 1...3 {
        let power = Power()
        let crashing = PlainTextRecognizer { _, _ in power.cut(); throw Power.Cut() }
        let scene = library.scene(store: PoweredStore(base: library.store, power: power), recognizer: crashing, time: time)
        try await scene.start()
        try await scene.advance(by: 5)
        await scene.engine.stop()
    }
    let scene = library.scene(recognizer: recognizer, time: time)
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("a.pdf").reasons == [.processingInterrupted] && scene.document("b.pdf").state == .review)
    #expect(recognizer.names == ["b.pdf"])
}

/// The scanner opens a file before it is a document, and a broken PDF can crash the system's parser.
@Test func doesNotCrashForEverWithOneFile() async throws {
    let library = try TestLibrary(), time = TestTime(), file = try library.addFile("_Inbox/a.pdf", letter(1))
    try library.addFile("_Inbox/b.pdf", letter(2))
    func scene(_ power: Power, _ parse: @escaping @Sendable (String) throws -> Void) -> EngineScene {
        var parts = library.parts(store: PoweredStore(base: library.store, power: power), time: time)
        parts.probe = PlainTextProbe(parse: parse)
        return EngineScene(library, parts, time)
    }
    for _ in 1...3 {
        let power = Power(), scene = scene(power) { if $0 == "a.pdf" { power.cut(); throw Power.Cut() } }
        try await scene.start()
        try await scene.advance(by: 5)
        #expect(!power.isOn)
        await scene.engine.stop()
    }
    let parsed = Mutex<[String]>([]), last = scene(Power()) { name in parsed.withLock { $0.append(name) } }
    try await last.start()
    for _ in 1...3 { try await last.advance(by: 5 * 60) }
    #expect(parsed.withLock { $0 } == ["b.pdf"])
    #expect(try last.document("a.pdf").reasons == [.damaged] && last.document("b.pdf").state == .review)

    // Another version is another file.
    try Data(letter(33).utf8).write(to: file)
    try await last.look()
    #expect(parsed.withLock { $0 } == ["b.pdf", "a.pdf"])
    #expect(try last.document("a.pdf").reasons == [.firstOfItsKind])
}

@Test func forgetsCrashesOnlyAfterAnOpening() async throws {
    struct Held: ReadabilityProbe {
        func opens(_ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void) async throws -> Bool {
            throw FileStoreError.notLocal
        }
    }
    let library = try TestLibrary(), url = try library.addFile("_Inbox/a.pdf", letter())
    let file = try #require(try library.files.entry(at: url))
    for _ in 1...2 { _ = try library.store.countOpening(of: file) }
    let held = CarefulProbe(base: Held(), files: library.files, store: library.store)
    await #expect(throws: FileStoreError.notLocal) { try await held.opens(url, as: .pdf) }
    #expect(try library.store.openings(of: file) == 2)
    let store = library.store
    let probe = CarefulProbe(base: PlainTextProbe { _ in try #expect(store.openings(of: file) == 3) }, files: library.files, store: store)
    #expect(try await probe.opens(url, as: .pdf))
    #expect(try store.openings(of: file) == 0)
}

// MARK: Errors at every call

private enum Break: CaseIterable, Sendable {
    /// One call fails.
    case once
    /// This call and all later ones fail, and then the app is started again.
    case fromThenOn
    /// The same, but the call has had its effect.
    case afterIt
    /// The app ends at this call to the files or to the database.
    case crash
}

/// Whatever fails, and whenever: no document is lost, none is filed twice, and none is left behind.
@Test(.serialized, arguments: [FileStoreError.other(EIO), .notLocal, .accessLost, .notFound, .noSpace], [Break.once, .fromThenOn, .afterIt])
private func losesNothingIfAnyCallFails(error: FileStoreError, way: Break) async throws { try await failAtEveryCall(way, error) }

/// `opendms-crashtest` ends a real process, but only around the move.
@Test func losesNothingIfTheAppEndsAtAnyCall() async throws { try await failAtEveryCall(.crash, .notFound) }

private func failAtEveryCall(_ way: Break, _ error: FileStoreError) async throws {
    var number = 0, hasFailed = true
    while hasFailed {
        hasFailed = try await withThrowingTaskGroup(of: Bool.self) { group in
            for offset in 1...6 { group.addTask { [number] in try await run(failing: number + offset, way, error) } }
            return try await group.reduce(true) { $0 && $1 }
        }
        number += 6
        try #require(number < 400)
    }
    // Less would mean that the hook does not see the calls.
    #expect(number > 15)
}

/// - Returns: Whether the call with this number was reached.
private func run(failing number: Int, _ way: Break, _ error: FileStoreError) async throws -> Bool {
    let library = try TestLibrary(), time = TestTime(), hasFailed = Mutex(false)
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    let before = library.checksums()
    let check = { @Sendable (call: HookedFiles.Call) in
        guard way != .crash, way == .once ? call.number == number : call.number >= number else { return }
        hasFailed.withLock { $0 = true }
        throw error
    }
    let power = Power(calls: way == .crash ? number - 1 : .max)
    let hooked = way == .afterIt ? HookedFiles(library.files, after: check) : HookedFiles(library.files, before: check)
    let broken = library.scene(
        store: PoweredStore(base: library.store, power: power), files: PoweredFiles(base: hooked, power: power), time: time)
    try await broken.start()
    for _ in 1...3 { try await broken.advance(by: 5) }
    await broken.engine.stop()
    #expect(library.checksums() == before, "call \(number), \(way)")

    let scene = library.scene(time: time)
    try await scene.start()
    for _ in 1...3 { try await scene.advance(by: 60) }
    let document = try scene.document("Scan 1.pdf")
    #expect(library.checksums() == before, "call \(number), \(way)")
    // It can have been the last of its attempts, and then the user decides.
    #expect([.filed, .review].contains(document.state), "call \(number), \(way): \(document.state)")
    #expect(try library.store.journal(for: document.id).filter { $0.state == .done }.count == (document.state == .filed ? 1 : 0))
    try library.expectConsistentIndex(library.store, [document.id])
    await scene.engine.stop()
    return hasFailed.withLock { $0 } || !power.isOn
}
