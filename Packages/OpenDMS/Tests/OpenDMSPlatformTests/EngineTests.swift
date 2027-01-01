import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

// MARK: From the inbox to the folder

@Test func filesNewDocumentsOneAfterTheOther() async throws {
    let library = try TestLibrary(), running = Mutex((now: 0, most: 0))
    try await library.confirmLetters(2)
    @Sendable func alone<Value>(_ value: Value) async throws -> Value {
        running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
        try await Task.sleep(for: .milliseconds(20))
        running.withLock { $0.now -= 1 }
        return value
    }
    let scene = library.scene(
        recognizer: PlainTextRecognizer { _, _ in try await alone(()) }, model: ModelStub { _ in try await alone(letterAnswer()) })
    try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try library.addFile("_Inbox/Scan 2.pdf", letter(2))
    let before = library.checksums()
    try await scene.start()
    #expect(try library.store.documents(in: [.pending]).isEmpty)  // Both could still change.
    try await scene.advance(by: 5)
    #expect(try scene.document("Scan 1.pdf").location == .folder(library.a.id, path: letterName))
    #expect(try scene.document("Scan 2.pdf").location == .folder(library.a.id, path: FileNamer.withSuffix(letterName, 2)))
    #expect(running.withLock { $0.most } == 1)
    #expect(library.checksums() == before)
    #expect(await scene.status == .idle)
    try library.expectConsistentIndex(library.store, [scene.document("Scan 1.pdf").id, scene.document("Scan 2.pdf").id])
}

@Test func suggestsWithTheSettingOff() async throws {
    let library = try TestLibrary(), scene = library.scene(alone: { false })
    try await library.confirmLetters(2)
    try await scene.start()
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").state == .review && scene.document("Scan 1.pdf").reasons == [.needsConfirmation])
    #expect(try await scene.engine.notices() == [])
}

/// Also after a restart, and after the file was edited.
@Test func neverFilesAReturnedDocumentAgain() async throws {
    let library = try TestLibrary(), time = TestTime(), model = ModelStub(), scene = library.scene(model: model, time: time)
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    let id = try scene.document("Scan 1.pdf").id
    _ = try await library.services().undo.undo(library.store.journal(for: id)[0].id)
    try await scene.look()
    await scene.engine.stop()
    let again = library.scene(model: model, time: time)
    try await again.start()
    try await again.advance(by: 5)
    await again.engine.processNow()
    try await again.rest()
    #expect(model.requests.count == 1)
    #expect(try scene.document("Scan 1.pdf").reasons == [.returnedByUndo])

    try Data(letter(7).utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    try await again.look()
    #expect(model.requests.count == 2)
    #expect(try scene.document("Scan 1.pdf").reasons == [.returnedByUndo])
    #expect(try library.store.journal(for: id).count == 2)
}

@Test func asksAboutADocumentThatTheUserPutsBack() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    try library.moveByHand("A/\(letterName)", to: "_Inbox/back.pdf")
    try await scene.look()
    let document = try scene.document("Scan 1.pdf")
    #expect(document.location == .inbox(name: "back.pdf") && document.state == .review && document.reasons == [.returnedByUndo])
}

/// The size is the same, so only the checksum tells.
@Test func readsADocumentAgainThatWasEditedAndPutBack() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try await library.confirmLetters(2)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    try Data(letter(2).utf8).write(to: library.url.appending(path: "A/\(letterName)"))
    try library.moveByHand("A/\(letterName)", to: "_Inbox/back.pdf")
    try await scene.look()
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review && document.reasons == [.returnedByUndo])
    #expect(try library.store.text(of: document.id).map(\.text) == [letter(2)])
}

@Test func leavesADocumentInTheInbox() async throws {
    let library = try TestLibrary(), scene = library.scene(alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    var document = try scene.document("Scan 1.pdf")
    document.state = .leftInInbox
    try library.store.save(document)
    for _ in 1...3 { try await scene.look() }
    #expect(try scene.document("Scan 1.pdf") == document)
}

/// The user decided that it stays there, and then an app has saved it. Only new content is a reason to
/// ask again, and then the user decides.
@Test(arguments: [false, true], [false, true])
func asksAgainAboutALeftDocumentOnlyWithNewContent(isNew: Bool, atomically: Bool) async throws {
    let library = try TestLibrary(), isOn = Mutex(false), time = TestTime(), model = ModelStub()
    try await library.confirmLetters(2)
    let scene = library.scene(model: model, time: time, alone: { isOn.withLock { $0 } })
    let file = try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    var document = try scene.document("Scan 1.pdf")
    document.state = .leftInInbox
    try library.store.save(document)
    isOn.withLock { $0 = true }
    // The new content has the same size, and also counts if it was saved while the app was closed.
    await scene.engine.stop()
    try Data(letter(isNew ? 7 : 1).utf8).write(to: file, options: atomically ? .atomic : [])
    let again = library.scene(model: model, time: time, alone: { isOn.withLock { $0 } })
    try await again.start()
    for _ in 1...3 { try await again.look() }
    let after = try again.document("Scan 1.pdf")
    #expect(after.state == (isNew ? .review : .leftInInbox) && after.reasons == (isNew ? [.returnedByUndo] : document.reasons))
    #expect(model.requests.count == (isNew ? 2 : 1))
    #expect(try library.store.journal(for: document.id).isEmpty)
    try library.expectConsistentIndex(library.store, [document.id])
}

// MARK: Recognizing files

@Test func followsAFileThatWasRenamedInTheInbox() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model, alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "_Inbox/Other.pdf")
    try library.addFile("_Inbox/Scan 1.pdf", letter(2))
    try await scene.look()
    let all = try library.store.documents(in: [.review])
    #expect(Set(all.map(\.location)) == [.inbox(name: "Other.pdf"), .inbox(name: "Scan 1.pdf")])
    #expect(all.first?.location == .inbox(name: "Other.pdf"))
    #expect(model.requests.count == 2)
}

/// Apps save into the same file, or into a new one that takes its place.
@Test(arguments: [false, true])
func readsAnEditedDocumentAgain(atomically: Bool) async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model, alone: { false })
    let file = try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    try Data(letter(2).utf8).write(to: file, options: atomically ? .atomic : [])
    try await scene.look()
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review && model.requests.count == 2)
    #expect(try library.store.text(of: document.id).map(\.text) == [letter(2)])
    try library.expectConsistentIndex(library.store, [document.id])
}

/// Only the user can say that the file is the document, see `ReviewReason.fileReplaced`.
@Test func readsAReplacedFileButDoesNotConfirmIt() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: letter()), scene = library.scene()
    var document = try #require(try library.store.document(id))
    (document.fileID, document.sha256, document.size, document.reasons) = (7, "old", 1, [.fileReplaced])
    try library.store.save(document)
    try await scene.start()
    try await scene.advance(by: 5)
    let read = try #require(try library.store.document(id))
    #expect(read.fileID == 7 && read.sha256 != "old" && read.size == Int64(letter().utf8.count))
    #expect(read.state == .review && read.reasons == [.fileReplaced, .firstOfItsKind] || read.reasons == [.fileReplaced])
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).count == 1)
    #expect(try await scene.engine.notices() == [.fileReplaced(id)])
}

/// Two names for one file. Filing one of them must not make the other one look like a new document.
@Test func processesAFileWithTwoNamesOnce() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    try await library.confirmLetters(2)
    let file = try library.addFile("_Inbox/Scan 1.pdf", letter())
    try FileManager.default.linkItem(at: file, to: library.inbox.appending(path: "Scan 2.pdf"))
    try await scene.start()
    for _ in 1...3 { try await scene.look() }
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .filed && model.requests.count == 1)
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).count == 3)
    #expect(exists(library.inbox.appending(path: "Scan 2.pdf")))
    #expect(try await scene.engine.notices() == [.sameFile(name: "Scan 2.pdf", document.id)])
}

@Test func dropsADocumentThatIsGone() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    model.setProblem(.notDownloaded)
    for name in ["gone.pdf", "moved.pdf"] { try library.addFile("_Inbox/\(name)", letter(name.count)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try library.store.documents(in: [.pending]).count == 2)
    try FileManager.default.removeItem(at: library.inbox.appending(path: "gone.pdf"))
    try library.moveByHand("_Inbox/moved.pdf", to: "B/by hand.pdf")
    try await scene.look()
    #expect(try scene.document("gone.pdf").state == .missing)
    let moved = try scene.document("moved.pdf")
    #expect(moved.state == .filed && moved.location == .folder(library.b.id, path: "by hand.pdf") && moved.filedAt != nil)
    #expect(try await scene.engine.notices() == [])
}

/// The app does not look into subfolders of the inbox, so nobody has filed the document there.
@Test func aSubfolderOfTheInboxIsNoPlaceForADocument() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    model.setProblem(.notDownloaded)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    try library.addFolder("_Inbox/later")
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "_Inbox/later/Scan 1.pdf")
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").state == .missing)
    try library.moveByHand("_Inbox/later/Scan 1.pdf", to: "_Inbox/Scan 1.pdf")
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").state == .pending)
}

@Test func listsOtherFilesAndDamagedOnes() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    try library.addFile("_Inbox/notes.txt", "text")
    let file = try library.addFile("_Inbox/Scan 1.pdf", "damaged")
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("notes.txt").state == .unsupported)
    try await scene.advance(by: 120)
    #expect(try scene.document("Scan 1.pdf").reasons == [.damaged] && model.requests.isEmpty)
    for _ in 1...3 { try await scene.advance(by: 600) }
    #expect(try library.store.documents(in: [.review]).count == 1 && model.requests.isEmpty)

    try Data(letter().utf8).write(to: file)
    try await scene.look()
    #expect(try scene.document("Scan 1.pdf").reasons == [.firstOfItsKind])
}

// MARK: Starting and stopping

/// The user switches the app off and on again, and the old work needs a moment to end.
@Test(arguments: [["start"], ["start", "stop"], ["start", "stop", "start"], ["start", "start"]])
func countsOnlyTheLastWish(_ wishes: [String]) async throws {
    let library = try TestLibrary(), gate = Gate()
    let recognizer = PlainTextRecognizer { _, number in if number == 1 { await gate.wait() } }, scene = library.scene(recognizer: recognizer)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    try await until("it reads") { recognizer.names.count == 1 }
    var stopping = [Task { await scene.engine.stop() }]
    try await until("it is told to stop") { await scene.engine.isStopping }
    for wish in wishes {
        if wish == "start" { await scene.engine.start() } else { stopping.append(Task { await scene.engine.stop() }) }
        try await until("it knows") { await scene.engine.wantsToRun == (wish == "start") }
    }
    gate.open()
    for task in stopping { await task.value }
    let mustRun = wishes.last == "start"
    if mustRun { try await scene.rest() }
    #expect(await (scene.engine.numberOfAlarms > 0) == mustRun)
    await scene.engine.triggered(.fileEvent)
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == (mustRun ? .review : .pending))
    // It can still be started.
    await scene.engine.start()
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == .review)
    await scene.engine.stop()
    #expect(await scene.engine.numberOfAlarms == 0 && scene.time.clock.sleepers == 0)
}

@Test func settlesInterruptedMovesBeforeItScans() async throws {
    let library = try TestLibrary(), scene = library.scene()
    let user = try await library.addDocument(at: .inbox(name: "a.pdf"))
    let automatic = try await library.addDocument(at: .inbox(name: "b.pdf"), content: letter(), state: .pending)
    let entry = try library.plan(user, to: .folder(library.b.id, path: "a.pdf"))
    _ = try library.plan(automatic, to: .folder(library.a.id, path: "b.pdf"), trigger: .automatic)
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try library.store.document(user)?.state == .filed && library.state(of: entry) == .notMoved)
    #expect(try library.store.document(automatic)?.reasons == [.firstOfItsKind])
    #expect(try library.store.plannedEntries().isEmpty && library.store.notedMoves().isEmpty)
    #expect(try await scene.engine.notices() == [])
}

@Test func takesOverRenamedFoldersAtTheStart() async throws {
    let library = try TestLibrary(), scene = library.scene()
    _ = try await library.folderService().refresh()
    try library.moveByHand("A", to: "New")
    try await scene.start()
    #expect(try library.store.folders().map(\.path) == ["New", "B"])
}

@Test func stopsInTheMiddleOfADocument() async throws {
    let library = try TestLibrary(), time = TestTime(), started = AsyncStream.makeStream(of: Void.self)
    let recognizer = PlainTextRecognizer { _, number in
        guard number == 1 else { return }
        started.continuation.yield()
        try await Task.sleep(for: .seconds(60))
    }
    let scene = library.scene(recognizer: recognizer, time: time)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    time.advance(by: 5)
    for await _ in started.stream { break }
    let id = try scene.document("Scan 1.pdf").id
    #expect(await scene.status == .working(id))
    await scene.engine.stop()
    #expect(try library.store.document(id)?.state == .pending)
    #expect(time.clock.sleepers == 0)

    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try library.store.document(id)?.state == .review)
}

@Test func reportsWhatItDoes() async throws {
    let library = try TestLibrary(), events = Mutex<[EngineEvent]>([])
    let scene = library.scene(log: { event in events.withLock { $0.append(event) } })
    let status = scene.engine.status, changes = scene.engine.changes
    let seen = Task { await status.prefix(3).reduce(into: []) { $0.append($1) } }
    try await scene.start()
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.look()
    let id = try scene.document("Scan 1.pdf").id
    for await _ in changes { break }
    // Who reads slowly gets only the latest.
    #expect(await scene.status == .idle)
    await scene.engine.stop()
    seen.cancel()
    let all = events.withLock { $0 }
    #expect(all.first == .started && all.last == .stopped && all.contains(.processed(id, .review)))
}

// MARK: Waiting

@Test func worksOnlyUnderGoodConditions() async throws {
    let library = try TestLibrary(), conditions = Mutex(MachineConditions(lowPowerMode: true, isHot: false)), model = ModelStub()
    let scene = library.scene(model: model, conditions: { conditions.withLock { $0 } })
    try await scene.start()
    #expect(await scene.status == .idle)
    try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try await scene.look()
    #expect(await scene.status == .waitingForConditions)
    conditions.withLock { $0.lowPowerMode = false }
    try await scene.advance(by: 60)
    #expect(model.requests.count == 1)
    #expect(await scene.status == .idle)

    conditions.withLock { $0.isHot = true }
    for number in 2...3 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.look()
    #expect(model.requests.count == 1)
    await scene.engine.processNow()
    try await scene.rest()
    #expect(model.requests.count == 3)
    try library.addFile("_Inbox/Scan 4.pdf", letter(4))
    try await scene.look()
    #expect(model.requests.count == 3)
}

@Test func givesTheMemoryBackAndWaits() async throws {
    let library = try TestLibrary(), model = ModelStub(), low = AsyncStream.makeStream(of: Void.self)
    let scene = library.scene(model: model, lowMemory: { low.stream })
    try await scene.start()
    low.continuation.yield()
    while model.unloads == 0 { try await Task.sleep(for: .milliseconds(5)) }
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.look()
    #expect(model.requests.isEmpty)
    #expect(await scene.status == .waitingForConditions)
    try await scene.advance(by: 5 * 60)
    #expect(model.requests.count == 1)
}

/// Otherwise the model would be loaded again at once.
@Test func waitsForMemoryBetweenTextAndModel() async throws {
    let library = try TestLibrary(), model = ModelStub(), low = AsyncStream.makeStream(of: Void.self)
    let recognizer = PlainTextRecognizer { _, _ in
        low.continuation.yield()
        while model.unloads == 0 { try await Task.sleep(for: .milliseconds(5)) }
    }
    let scene = library.scene(recognizer: recognizer, model: model, lowMemory: { low.stream })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    while await scene.status != .waitingForConditions { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.requests.isEmpty && recognizer.names.count == 1)
    try await scene.advance(by: 5 * 60)
    #expect(model.requests.count == 1 && recognizer.names.count == 1)
}

/// Loading it takes longer than a letter, so it stays there for a whole pile if there is enough memory.
@Test(arguments: [(8, false), (16, true), (64, true)])
func keepsTheModelForAPileIfThereIsEnoughMemory(gigabytes: UInt64, isKept: Bool) async throws {
    let library = try TestLibrary(), isLoaded = Mutex(false), seen = Mutex<[Bool]>([])
    let model = ModelStub({ _ in
        isLoaded.withLock { $0 = true }
        return letterAnswer()
    }, unloading: { isLoaded.withLock { $0 = false } })
    let recognizer = PlainTextRecognizer { _, _ in seen.withLock { $0.append(isLoaded.withLock { $0 }) } }
    let scene = library.scene(recognizer: recognizer, model: model, memory: gigabytes << 30)
    for number in 1...3 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(seen.withLock { $0 } == [false, isKept, isKept])
}

/// The Mac had too little memory a short time ago, so the two must not share it.
@Test func unloadsTheModelBeforeTheTextAfterLowMemory() async throws {
    let library = try TestLibrary(), low = AsyncStream.makeStream(of: Void.self), atText = Mutex<[Int]>([]), model = ModelStub()
    let recognizer = PlainTextRecognizer { _, _ in atText.withLock { $0.append(model.unloads) } }
    let scene = library.scene(recognizer: recognizer, model: model, lowMemory: { low.stream })
    try await scene.start()
    low.continuation.yield()
    while model.unloads == 0 { try await Task.sleep(for: .milliseconds(5)) }
    for number in 1...3 {
        try library.addFile("_Inbox/Scan \(number).pdf", letter(number))
        try await scene.look()
        try await scene.advance(by: 5 * 60)
    }
    // The first two after 5 minutes, the third after more than 10.
    #expect(atText.withLock { $0 } == [2, 3, 3])
}

@Test func asksTheNewModelAtOnce() async throws {
    let library = try TestLibrary(), old = ModelStub(), new = ModelStub(), scene = library.scene(model: old)
    old.setProblem(.notChosen)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(await scene.status == .modelProblem(.notChosen))
    await scene.engine.setClassifier(new)
    try await scene.rest()
    #expect(new.requests.count == 1 && old.requests.isEmpty)
    #expect(await scene.status == .idle)
}

@Test func changesTheModelDuringAnAnswer() async throws {
    let library = try TestLibrary(), new = ModelStub(), started = AsyncStream.makeStream(of: Void.self)
    let old = ModelStub { _ in
        started.continuation.yield()
        try await Task.sleep(for: .seconds(60))
        return letterAnswer(folder: "B")
    }
    let scene = library.scene(model: old, alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    for await _ in started.stream { break }
    await scene.engine.setClassifier(new)
    try await scene.rest()
    #expect(new.requests.count == 1)
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review)
    #expect(try library.store.latestSuggestion(for: document.id)?.suggestion?.folderName == "A")
}

/// Somebody sets the clock back by a year while the inbox is scanned, and there is no event for the
/// next file.
@Test func scansEveryTenMinutesAtLeast() async throws {
    let library = try TestLibrary(), time = TestTime(), hasChanged = Mutex(false)
    let files = HookedFiles(library.files, after: { call in
        guard call.name == .entry, call.url.lastPathComponent == "second.pdf", time.uptime == 0 else { return }
        if hasChanged.withLock({ let old = $0; $0 = true; return !old }) { time.setBack(by: 86400 * 365) }
    })
    let scene = library.scene(files: files, time: time)
    for number in 1...2 { try library.addFile("_Inbox/\(["first", "second"][number - 1]).pdf", letter(number)) }
    try await scene.start()
    try library.addFile("_Inbox/third.pdf", letter(3))
    try await scene.advance(by: 600)
    for _ in 1...3 { try await scene.advance(by: 10) }
    #expect(hasChanged.withLock { $0 })
    #expect(try library.store.documents(in: [.review]).count == 3)
}

/// Every pass of the loop has to end in a pause. This counts what an idle engine does.
@Test func restsWhenThereIsNothingToDo() async throws {
    let library = try TestLibrary(), scans = Mutex(0), inbox = library.inbox, model = ModelStub()
    let files = HookedFiles(library.files, before: { call in
        if call.name == .names, call.url == inbox { scans.withLock { $0 += 1 } }
    })
    let scene = library.scene(files: files, model: model, alone: { false })
    for number in 1...3 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    let before = scans.withLock { $0 }
    for _ in 1...60 { try await scene.advance(by: 60) }
    #expect(scans.withLock { $0 } - before <= 7)
    #expect(model.requests.count == 3)
}
