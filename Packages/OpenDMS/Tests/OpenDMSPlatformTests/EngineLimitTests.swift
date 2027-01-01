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
