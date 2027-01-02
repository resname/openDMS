import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// One document, or one call that never ends, must not stop all others.

enum Work: CaseIterable { case text, model }

private extension TestLibrary {
    /// `a.pdf` needs `delay` for its text or its answer.
    func scene(
        _ work: Work, pages: Int? = nil, time: TestTime = TestTime(), delay: @escaping @Sendable (_ number: Int) async throws -> Void
    ) -> (EngineScene, PlainTextRecognizer, ModelStub) {
        let calls = Mutex(0)
        @Sendable func wait() async throws { try await delay(calls.withLock { $0 += 1; return $0 }) }
        let recognizer = PlainTextRecognizer(pages: pages) { file, _ in
            if work == .text, file.lastPathComponent == "a.pdf" { try await wait() }
        }
        let model = ModelStub { request in
            if work == .model, request.documentText.contains("1001") { try await wait() }
            return letterAnswer()
        }
        return (scene(recognizer: recognizer, model: model, time: time), recognizer, model)
    }
}

private func started(_ work: Work, _ recognizer: PlainTextRecognizer, _ model: ModelStub, _ count: Int = 1) -> Bool {
    work == .text ? recognizer.names.filter { $0 == "a.pdf" }.count == count
        : model.requests.filter { $0.documentText.contains("1001") }.count == count
}

/// The call ends when it is cancelled, as it should.
@Test(arguments: [(Work.text, nil, 30), (.text, 3, 6), (.text, 400, 30), (.model, nil, 10)] as [(Work, Int?, Double)])
func endsWorkThatTakesTooLong(work: Work, pages: Int?, minutes: Double) async throws {
    let library = try TestLibrary()
    let (scene, recognizer, model) = library.scene(work, pages: pages) { _ in try await Task.sleep(for: .seconds(100_000)) }
    try library.addFile("_Inbox/a.pdf", letter(1))
    try library.addFile("_Inbox/b.pdf", letter(2))
    try await scene.start()
    scene.time.advance(by: 5)
    for attempt in 1...3 {
        try await until("the work begins") { started(work, recognizer, model, attempt) }
        // The limit begins with the work.
        try await until("somebody looks at the clock") { await scene.time.clock.sleepers > scene.engine.numberOfAlarms }
        scene.time.advance(by: minutes * 60 - 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await scene.status == .working(try scene.document("a.pdf").id))
        scene.time.advance(by: 1)
        try await scene.rest()
        #expect(try scene.document("b.pdf").state == .review)
        #expect(try scene.document("a.pdf").state == (attempt < 3 ? .pending : .review))
        scene.time.advance(by: 5 * 60)
    }
    #expect(try scene.document("a.pdf").reasons == [work == .text ? .recognitionFailed : .processingInterrupted])
    #expect(try await scene.engine.notices() == [])
}

/// Nobody can end such a call. The others go on, as far as they do not need what is busy.
@Test(arguments: Work.allCases)
func goesOnIfACallNeverEnds(work: Work) async throws {
    let library = try TestLibrary(), gate = Gate()
    let (scene, recognizer, model) = library.scene(work) { if $0 == 1 { await gate.wait() } }
    for (number, name) in ["a", "b", "c"].enumerated() { try library.addFile("_Inbox/\(name).pdf", letter(number + 1)) }
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("the work begins") { started(work, recognizer, model) }
    let id = try scene.document("a.pdf").id
    for _ in 1...2 {
        try await until("somebody looks at the clock") { await scene.time.clock.sleepers > scene.engine.numberOfAlarms }
        scene.time.advance(by: 30 * 60)
        try await Task.sleep(for: .milliseconds(30))
    }
    for _ in 1...5 { try await scene.advance(by: 3600) }
    #expect(try await scene.engine.notices() == [.workNeverEnds(id)])
    #expect(try library.store.documents(in: [.review]).count == (work == .text ? 2 : 0))
    if work == .model { #expect(await scene.status == .modelProblem(.notReady)) }
    // It is not asked again while the first call runs.
    #expect(started(work, recognizer, model) && model.requests.count == (work == .text ? 2 : 1))

    gate.open()
    try await until("the call is over") { try await scene.engine.notices() == [] }
    try await scene.rest()
    #expect(try library.store.documents(in: [.review]).count == 3)
    #expect(await scene.status == .idle)
}

/// The user chooses another model because this one does nothing anymore.
@Test(arguments: [false, true])
func anotherModelWorksAfterOneThatNeverAnswers(atOnce: Bool) async throws {
    let library = try TestLibrary(), gate = Gate(), other = ModelStub(id: "other")
    let (scene, recognizer, model) = library.scene(.model) { _ in await gate.wait() }
    for number in 1...3 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("the model is asked") { started(.model, recognizer, model) }
    if atOnce { await scene.engine.setClassifier(other) }
    try await until("it is given up") {
        scene.time.advance(by: 10 * 60)
        return try await scene.engine.notices().count == 1
    }
    try await scene.rest()
    if !atOnce {
        #expect(await scene.status == .modelProblem(.notReady))
        await scene.engine.setClassifier(other)
    }
    try await scene.advance(by: 5)
    #expect(other.requests.count == 2 && model.requests.count == 1)
    gate.open()
    try await until("all are done") {
        // The first one waits for its next attempt.
        scene.time.advance(by: 60)
        return try library.store.documents(in: [.review]).count == 3
    }
}

/// Every minute, for whoever looks at the clock again and again.
private func pass(_ minutes: Int, _ scene: EngineScene) async throws {
    for _ in 0..<minutes {
        scene.time.advance(by: 60)
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// As in the app. Nothing that needs the model goes on, and only a new start helps.
@Test(arguments: [8, 16] as [UInt64], [false, true])
func waitsForTheSameModelWhateverTheAppSays(gigabytes: UInt64, isBeforeTheLimit: Bool) async throws {
    let library = try TestLibrary(), gate = Gate(), low = AsyncStream.makeStream(of: Void.self)
    let model = ModelStub { request in
        if request.documentText.contains("1001") { await gate.wait() }
        return letterAnswer()
    }
    let manager = ModelManager(factory: { _ in model })
    try await manager.select(.apple)
    let scene = library.scene(model: manager, lowMemory: { low.stream }, memory: gigabytes << 30)
    for number in 1...3 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("the model is asked") { model.requests.count == 1 }
    let id = try scene.document("1.pdf").id, unloads = model.unloads
    if !isBeforeTheLimit {
        try await until("it is given up") {
            scene.time.advance(by: 10 * 60)
            return try await !scene.engine.notices().isEmpty
        }
    }
    await scene.engine.setClassifier(manager)
    low.continuation.yield()
    try await pass(90, scene)
    await scene.engine.setClassifier(manager)
    try await pass(30, scene)
    try await scene.rest()
    #expect(await scene.status == .modelProblem(.notReady))
    #expect(try await scene.engine.notices() == [.workNeverEnds(id)])
    #expect(model.requests.count == 1 && model.unloads == unloads)
    for name in ["2.pdf", "3.pdf"] {
        let document = try scene.document(name)
        #expect(try document.state == .pending && library.store.attempts(for: document.id) == 0)
    }

    gate.open()
    try await until("all are done") {
        try await pass(1, scene)
        return try library.store.documents(in: [.review]).count == 3
    }
    #expect(try await scene.engine.notices() == [])
    await scene.engine.stop()
}

/// The end of an old call says nothing about the one that is stuck now.
@Test func theStateBelongsToTheCall() async throws {
    let library = try TestLibrary(), gates = [Gate(), Gate()]
    let models = gates.map { gate in
        ModelStub { _ in
            await gate.wait()
            return letterAnswer()
        }
    }
    let scene = library.scene(model: models[0])
    for number in 1...4 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    scene.time.advance(by: 5)
    for (number, model) in models.enumerated() {
        if number == 1 { await scene.engine.setClassifier(model) }
        try await until("the model is asked") { model.requests.count == 1 }
        try await pass(15, scene)
        #expect(await scene.status == .modelProblem(.notReady))
        #expect(try await scene.engine.notices() == [.workNeverEnds(scene.document("\(number + 1).pdf").id)])
    }
    gates[0].open()
    try await pass(60, scene)
    #expect(models.map(\.requests.count) == [1, 1])
    #expect(await scene.status == .modelProblem(.notReady))
    gates[1].open()
    try await until("the others are asked") {
        try await pass(1, scene)
        return models[1].requests.count >= 3
    }
    await scene.engine.stop()
}

/// A model whose memory cannot be freed.
private struct Clinging: DocumentClassifier {
    let base = ModelStub(), gate = Gate(), asked = AsyncStream.makeStream(of: Void.self)
    var descriptor: ModelDescriptor { base.descriptor }
    func availability() async throws -> ClassifierAvailability { .available }
    func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer { try await base.classify(request) }
    func unload() async {
        await base.unload()
        asked.continuation.yield()
        await gate.wait()
    }
}

@Test func doesNotReadIfTheMemoryCannotBeFreed() async throws {
    let library = try TestLibrary(), model = Clinging(), recognizer = PlainTextRecognizer()
    let low = AsyncStream.makeStream(of: Void.self)
    let scene = library.scene(recognizer: recognizer, model: model, lowMemory: { low.stream }, memory: 8 << 30)
    try library.addFile("_Inbox/a.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    for await _ in model.asked.stream { break }
    try await until("it is given up") {
        try await pass(1, scene)
        return await scene.status == .modelProblem(.notReady)
    }
    low.continuation.yield()
    try await pass(60, scene)
    #expect(model.base.unloads == 1)
    let id = try scene.document("a.pdf").id
    #expect(try recognizer.names.isEmpty && library.store.attempts(for: id) == 0)
    #expect(try await scene.engine.notices() == [.workNeverEnds(id)])
    model.gate.open()
    try await until("it is done") {
        try await pass(1, scene)
        return try scene.document("a.pdf").state == .review
    }
    await scene.engine.stop()
}

/// The time stands still in this test, so `stop` waits for nothing.
@Test(.timeLimit(.minutes(2))) func stopsWhileTheMemoryIsFreed() async throws {
    let library = try TestLibrary(), model = Clinging(), scene = library.scene(model: model, memory: 8 << 30)
    try library.addFile("_Inbox/a.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    for await _ in model.asked.stream { break }
    await scene.engine.stop()
    #expect(try scene.document("a.pdf").state == .pending)
    model.gate.open()
}

@Test func beginsNothingIfItIsCancelledAlready() async throws {
    let time = TestTime(), limit = TimeLimit(clock: time.clock, uptime: { time.uptime }), hasBegun = Mutex(false)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await limit.run(60) { hasBegun.withLock { $0 = true } }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!hasBegun.withLock { $0 })
}

/// Every one of them keeps a thread and memory for ever.
@Test func startsNoMoreWorkAfterTwoCallsThatNeverEnd() async throws {
    let library = try TestLibrary(), gate = Gate(), recognizer = PlainTextRecognizer { _, number in if number <= 4 { await gate.wait() } }
    let scene = library.scene(recognizer: recognizer)
    for number in 1...4 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("two are given up") {
        scene.time.advance(by: 10 * 60)
        return try await scene.engine.notices().count == 2
    }
    for _ in 1...20 { try await scene.advance(by: 10 * 60) }
    #expect(recognizer.names.count == 2)
    #expect(try await scene.engine.notices().count == 2)
    gate.open()
    try await until("all are done") {
        scene.time.advance(by: 60)
        return try library.store.documents(in: [.review]).count == 4
    }
}

/// While the Mac sleeps, nobody works.
@Test func sleepIsNotWork() async throws {
    let library = try TestLibrary(), gate = Gate()
    let (scene, recognizer, model) = library.scene(.text) { _ in
        await gate.wait()
        try Task.checkCancellation()
    }
    try library.addFile("_Inbox/a.pdf", letter(1))
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("the work begins") { started(.text, recognizer, model) }
    try await until("somebody looks at the clock") { await scene.time.clock.sleepers > scene.engine.numberOfAlarms }
    scene.time.sleep(for: 8 * 3600)
    try await Task.sleep(for: .milliseconds(50))
    gate.open()
    try await scene.rest()
    #expect(try scene.document("a.pdf").state == .review && recognizer.names.count == 1)
}

/// The user quits three times while the same document is read. The app does not wait for the end of it.
@Test func quittingIsNoAttempt() async throws {
    let library = try TestLibrary(), time = TestTime(), gate = Gate()
    let (_, recognizer, model) = library.scene(.text, time: time) { if $0 <= 3 { await gate.wait() } }
    try library.addFile("_Inbox/a.pdf", letter(1))
    var stopping: [Task<Void, Never>] = []
    for number in 1...3 {
        let scene = library.scene(recognizer: recognizer, model: model, time: time)
        await scene.engine.start()
        try await until("the file is read") {
            time.advance(by: 5)
            return started(.text, recognizer, model, number)
        }
        stopping.append(Task { await scene.engine.stop() })
        try await until("it is told to stop") { await scene.engine.isStopping }
        // The app can be gone before the work has noticed.
        let id = try scene.document("a.pdf").id
        #expect(try library.store.countAttempt(for: id) == 1)
        try library.store.setAttempts(0, for: id)
    }
    let scene = library.scene(recognizer: recognizer, model: model, time: time)
    await scene.engine.start()
    try await until("it is done") {
        time.advance(by: 5)
        return try library.store.documents(in: [.review]).count == 1
    }
    #expect(try scene.document("a.pdf").reasons == [.firstOfItsKind])
    gate.open()
    for task in stopping { await task.value }
    await scene.engine.stop()
}

/// What the model said is still there, but nobody has compared it with the text. The others go on.
@Test(arguments: [false, true]) func asksIfTheChecksTakeTooLong(endsInTime: Bool) async throws {
    let library = try TestLibrary(), time = TestTime(), isBusy = Mutex(false), isOver = Mutex(false)
    var parts = library.parts(time: time)
    parts.check = { input in
        guard input.text.contains("1001") else { return DocumentChecker().reasons(for: input) }
        isBusy.withLock { $0 = true }
        while !isOver.withLock({ $0 }), !(endsInTime && Task.isCancelled) { usleep(2000) }
        return []
    }
    defer { isOver.withLock { $0 = true } }
    let scene = EngineScene(library, parts, time)
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    await scene.engine.start()
    try await until("the checks begin") {
        time.advance(by: 1)
        return isBusy.withLock { $0 }
    }
    for _ in 1...(endsInTime ? 1 : 2) {
        try await until("somebody looks at the clock") { await time.clock.sleepers > scene.engine.numberOfAlarms }
        time.advance(by: 60)
        try await Task.sleep(for: .milliseconds(30))
    }
    try await scene.rest()
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review && document.reasons.contains(.checksIncomplete))
    #expect(document.metadata?.title == "Beitragsrechnung")
    #expect(try !library.store.text(of: document.id).isEmpty)
    #expect(try scene.document("Scan 2.pdf").state == .review)
    #expect(try await scene.engine.notices() == (endsInTime ? [] : [.workNeverEnds(document.id)]))
    isOver.withLock { $0 = true }
    try await until("the checks are over") { try await scene.engine.notices() == [] }
    await scene.engine.stop()
}

/// From the recognized text to the review, nothing takes long only because a page has no spaces or line ends.
@Test(.timeLimit(.minutes(1)), arguments: ["a", "14.03.2026 "])
func aPageThatIsOneLineGoesToReview(part: String) async throws {
    let library = try TestLibrary(), scene = library.scene()
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter() + "\n" + String(repeating: part, count: 200_000 / part.count))
    try await scene.start()
    try await scene.advance(by: 5)
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review && document.reasons == [.checksIncomplete])
    #expect(document.metadata?.title == "Beitragsrechnung")
}
