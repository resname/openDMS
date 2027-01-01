import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

extension EngineScene {
    fileprivate var notices: [Notice] { get async throws { try await engine.notices() } }
}

// MARK: Files that wait

@Test func showsAFileThatWaitsForICloud() async throws {
    let library = try TestLibrary(), time = TestTime(), scene = library.scene(time: time)
    let file = try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try library.files.makePlaceholder(file)
    try library.addFile("_Inbox/Scan 2.pdf", letter(2))
    try await scene.start()
    try await scene.advance(by: 9 * 60)
    #expect(try await scene.notices == [])
    // The others do not wait for it.
    #expect(try scene.document("Scan 2.pdf").state == .review)
    await scene.engine.stop()

    // The app is closed for a while, and iCloud still does not deliver.
    time.advance(by: 120)
    let again = library.scene(time: time)
    try await again.start()
    let document = try scene.document("Scan 1.pdf")
    #expect(document.state == .waitingForICloud)
    let waiting = try #require(try library.store.waitingFiles().first)
    #expect(try await again.notices == [.fileWaits(waiting)] && waiting.cause == .iCloud && waiting.name == "Scan 1.pdf")
    #expect(!library.files.state.withLock { $0.downloads }.isEmpty)

    library.files.state.withLock { $0.placeholders = [] }
    for _ in 1...2 { try await again.advance(by: 65) }
    #expect(try library.store.document(document.id)?.state == .review)
    #expect(try await again.notices == [])
}

/// The other app lets the probe read, but not the checksum.
@Test func showsAFileThatAnotherAppKeeps() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try library.addFile("_Inbox/Scan 2.pdf", letter(2))
    library.files.state.withLock { $0.held = ["Scan 1.pdf"] }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try scene.document("Scan 2.pdf").state == .review)
    for _ in 1...11 { try await scene.advance(by: 60) }
    #expect(try scene.document("Scan 1.pdf").state == .pending)
    let waiting = try #require(try library.store.waitingFiles().first)
    #expect(try await scene.notices == [.fileWaits(waiting)] && waiting.cause == .otherApp)

    library.files.state.withLock { $0.held = [] }
    for _ in 1...2 { try await scene.advance(by: 60) }
    #expect(try scene.document("Scan 1.pdf").state == .review)
    #expect(try await scene.notices == [])
}

@Test func showsAFileThatChangesAgainAndAgain() async throws {
    let library = try TestLibrary(), scene = library.scene(), file = try library.addFile("_Inbox/Scan 1.pdf", "0")
    try await scene.start()
    for number in 1...160 {
        try Data(String(repeating: "x", count: number).utf8).write(to: file)
        try await scene.advance(by: 4.9)
    }
    let notices = try await scene.notices
    guard case .fileWaits(let waiting) = notices.first else { Issue.record(); return }
    #expect(waiting.cause == .otherApp && notices.count == 1)
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).isEmpty)
}

@Test func showsAFileAboutWhichTheSystemSaysNothing() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    library.files.state.withLock { $0.unreadable = ["Scan 1.pdf"] }
    try await scene.start()
    for _ in 1...11 { try await scene.advance(by: 60) }
    let waiting = try #require(try library.store.waitingFiles().first)
    #expect(try await scene.notices == [.fileWaits(waiting)] && waiting.cause == .unreadable)
}

@Test func showsThatTheLibraryIsOnlyInICloud() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try library.files.makePlaceholder(library.url)
    try await scene.start()
    #expect(try await scene.notices == [.waitingForMainFolders])
    #expect(library.files.state.withLock { $0.downloads }.contains { $0.lastPathComponent == "library" })
    library.files.state.withLock { $0.placeholders = [] }
    try await scene.advance(by: 60)
    try await scene.advance(by: 5)
    #expect(try scene.document("Scan 1.pdf").state == .review)
    #expect(try await scene.notices == [])
}

// MARK: Moves

@Test func saysForWhichFileAMoveWaits() async throws {
    let blocked = AsyncStream.makeStream(of: Never.self), library = try TestLibrary()
    try await library.confirmLetters(2)
    let files = MovesWait(base: library.files, end: blocked.stream)
    let scene = library.scene(files: files)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    scene.time.advance(by: 5)
    while await scene.runningMove == nil { try await Task.sleep(for: .milliseconds(5)) }
    let entry = try #require(await scene.runningMove)
    // The test library has its own time, which is long ago.
    #expect(try await scene.notices == [.moveWaitsForOtherApp(entry)])
    #expect(entry.source == .inbox(name: "Scan 1.pdf"))
    let changes = scene.engine.changes
    scene.time.advance(by: 10)
    for await _ in changes { break }

    blocked.continuation.finish()
    try await scene.rest()
    #expect(try await scene.notices == [] && scene.document("Scan 1.pdf").state == .filed)
}

private struct MovesWait: FileStore {
    let base: any FileStore
    let end: AsyncStream<Never>
    func list(_ directory: URL) throws -> [FileEntry] { try base.list(directory) }
    func names(in directory: URL) throws -> [String] { try base.names(in: directory) }
    func entry(at url: URL) throws -> FileEntry? { try base.entry(at: url) }
    func requestDownload(_ url: URL) throws { try base.requestDownload(url) }
    func sha256(of url: URL) async throws -> String { try await base.sha256(of: url) }
    func moveExclusively(from: URL, to: URL) async throws {
        for await _ in end {}
        try await base.moveExclusively(from: from, to: to)
    }
    func createDirectory(_ url: URL) throws { try base.createDirectory(url) }
    func flush(_ items: [URL]) async throws { try await base.flush(items) }
    func sameVolume(_ a: URL, _ b: URL) throws -> Bool { try base.sameVolume(a, b) }
}

/// The folder of an interrupted move is only in iCloud, so nobody can say what happened.
@Test func showsAnInterruptedMoveUntilItIsSettled() async throws {
    let library = try TestLibrary(), scene = library.scene()
    let id = try await library.addDocument()
    let entry = try library.plan(id, to: .folder(library.b.id, path: "a.pdf"))
    try library.files.makePlaceholder(library.url.appending(path: "B"))
    try await scene.start()
    #expect(try await scene.notices.contains(.moveUnfinished(entry)))
    library.files.state.withLock { $0.placeholders = [] }
    for _ in 1...2 { try await scene.advance(by: 60) }
    #expect(try library.store.document(id)?.state == .filed)
    #expect(try await scene.notices == [])
}

/// A move of the user can be interrupted while the engine runs, for example by a full disk.
@Test func settlesMovesThatAreInterruptedLater() async throws {
    let library = try TestLibrary(), scene = library.scene()
    try await scene.start()
    let id = try await library.addDocument()
    _ = try library.plan(id, to: .folder(library.b.id, path: "a.pdf"))
    try await scene.look()
    #expect(try library.store.document(id)?.state == .filed && library.store.plannedEntries().isEmpty)
}

@Test func showsAMoveThatCouldNotBeCheckedAfterARestart() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer.move(id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .user)
    let store = try library.restartedStore(), scene = library.scene(store: store)
    library.files.state.withLock { $0.unreadable = ["A", "a.pdf"] }
    try await scene.start()
    let entry = try #require(try store.entriesToCheck().first)
    #expect(try await scene.notices.contains(.moveUnchecked(entry)))
    library.files.state.withLock { $0.unreadable = [] }
    try await scene.advance(by: 60)
    #expect(try await scene.notices == [] && store.entriesToCheck().isEmpty && store.notedMoves().isEmpty)
}

/// An undo that was interrupted is not repeated. That is reported only once by `Recovery`, but the
/// notice stays.
@Test func keepsTheNoticeOfAMoveThatDidNotHappen() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer.move(id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .user)
    let entry = try library.plan(id, to: .inbox(name: "Scan 1.pdf"), kind: .undo)
    try await library.scene().start()
    let scene = library.scene(store: try library.reopenedStore())
    try await scene.start()
    let notices = try await scene.notices
    guard case .moveNotDone(let left) = notices.first else { Issue.record(); return }
    #expect(left.id == entry.id && notices.count == 1)
    try await scene.engine.dismiss(left.id)
    #expect(try await scene.notices == [])
}

@Test func warnsWithBothPathsIfAFileIsGoneAfterAMove() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(), scene = library.scene()
    let entry = try library.plan(id, to: .folder(library.a.id, path: "a.pdf"))
    try FileManager.default.moveItem(at: library.inbox.appending(path: "Scan 1.pdf"), to: library.root.appending(path: "away.pdf"))
    try await scene.start()
    let notices = try await scene.notices
    guard case .notFoundAfterMove(let gone) = notices.first else { Issue.record(); return }
    #expect(gone.id == entry.id && gone.source == .inbox(name: "Scan 1.pdf") && gone.target == entry.target && notices.count == 1)
    // It turns up again.
    try FileManager.default.moveItem(at: library.root.appending(path: "away.pdf"), to: library.inbox.appending(path: "back.pdf"))
    try await scene.look()
    #expect(try library.store.document(id)?.state == .review)
    #expect(try await scene.notices == [])
}

@Test func showsADocumentThatWasFoundAtItsOldPlace() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer.move(id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .user)
    // What a power failure does to a move.
    try library.moveByHand("A/a.pdf", to: "_Inbox/Scan 1.pdf")
    let store = try library.restartedStore(), scene = library.scene(store: store)
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(try store.document(id)?.state == .review)
    #expect(try await scene.notices == [.foundAtOldPlace(id)])
}

// MARK: Folders

@Test func showsFoldersThatNeedTheUser() async throws {
    let library = try TestLibrary(), scene = library.scene()
    _ = try await library.folderService().refresh()
    try FileManager.default.moveItem(at: library.url.appending(path: "A"), to: library.root.appending(path: "A"))
    library.files.state.withLock { $0.unreadable = ["B"] }
    try await scene.start()
    // It could be in B. That one is where the index has it, so filing into it goes on.
    #expect(try await scene.notices == [.folderUnchecked(library.a.id)])
    library.files.state.withLock { $0.unreadable = [] }
    try await scene.advance(by: 60)
    #expect(try await scene.notices == [.folderMissing(library.a.id)])

    var lost = try #require(try library.store.folders().first)
    (lost.path, lost.isActive, lost.lostPath) = ("", false, "A")
    try library.store.save(lost)
    #expect(try await scene.notices == [.folderLost(library.a.id, lastPath: "A")])
}

/// Each look loads one more level from iCloud, so the next one comes soon, and then less and less often.
@Test func looksAgainSoonForFoldersInICloud() async throws {
    let library = try TestLibrary(), lists = Mutex(0), b = library.url.appending(path: "B")
    let files = HookedFiles(library.files, before: { call in
        if call.name == .requestDownload, call.url.lastPathComponent == "Inner" { lists.withLock { $0 += 1 } }
    })
    try library.addFolder("B/Inner")
    _ = try await library.folderService().refresh()
    try library.moveByHand("A", to: "B/Inner/A")
    try library.files.makePlaceholder(b.appending(path: "Inner"))
    let scene = library.scene(files: files)
    try await scene.start()
    #expect(try await scene.notices == [.folderUnchecked(library.a.id)])
    var counts = [lists.withLock { $0 }]
    // After an hour, the comparison looks there as well.
    for minutes in [1, 5, 30] {
        for _ in 1..<minutes { try await scene.advance(by: 60) }
        #expect(lists.withLock { $0 } == counts.last)
        try await scene.advance(by: 60)
        counts.append(lists.withLock { $0 })
    }
    #expect(zip(counts, counts.dropFirst()).allSatisfy { $0 < $1 })
    library.files.state.withLock { $0.placeholders = [] }
    for _ in 1...60 { try await scene.advance(by: 60) }
    #expect(try await scene.notices == [])
    #expect(try library.store.folders().first?.path == "B/Inner/A")
}

// MARK: After a decision of the user

/// The notice is gone as soon as the user has said where the folder is, also while the engine is busy.
@Test func forgetsAFolderThatTheUserHasFound() async throws {
    let library = try TestLibrary(), scene = library.scene()
    _ = try await library.folderService().refresh()
    for name in ["A", "B"] { try FileManager.default.moveItem(at: library.url.appending(path: name), to: library.root.appending(path: name)) }
    try await scene.start()
    #expect(try await scene.notices == [.folderMissing(library.a.id), .folderMissing(library.b.id)])
    // Something else about a folder settles nothing.
    var other = try #require(try library.store.folders().last)
    other.details = "New description"
    try library.store.save(other)
    // The same folder with another name, and another folder with the same name.
    try FileManager.default.moveItem(at: library.root.appending(path: "A"), to: library.url.appending(path: "A new"))
    _ = try await library.folderService().relocate(library.a.id, to: library.url.appending(path: "A new"))
    #expect(try await scene.notices == [.folderMissing(library.b.id)])
    try library.addFolder("B")
    _ = try await library.folderService().relocate(library.b.id, to: library.url.appending(path: "B"))
    #expect(try await scene.notices == [])

    try library.moveByHand("A new", to: "Renamed")
    await scene.engine.storeChanged()
    try await scene.rest()
    #expect(try await scene.notices == [] && library.store.folders().map(\.path) == ["Renamed", "B"])
}

/// The user wants a document to be read again.
@Test func readsADocumentAgainAtOnceIfTheAppSaysSo() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    var document = try scene.document("Scan 1.pdf")
    #expect(document.state == .review && model.requests.count == 1)
    document.state = .pending
    try library.store.save(document)
    await scene.engine.storeChanged()
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == .review && model.requests.count == 2)
}

/// It waits after a failure, and the user does not want to wait.
@Test func readsAFailedDocumentAgainAtOnceIfTheUserSaysSo() async throws {
    let library = try TestLibrary()
    let recognizer = PlainTextRecognizer { _, _ in throw TextRecognitionError.failed }
    let scene = library.scene(recognizer: recognizer)
    for number in 1...2 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    #expect(recognizer.names == ["1.pdf", "2.pdf"])
    // As "process again" does.
    try library.store.setAttempts(0, for: try scene.document("2.pdf").id)
    await scene.engine.storeChanged()
    try await scene.rest()
    #expect(recognizer.names == ["1.pdf", "2.pdf", "2.pdf"])
    await scene.engine.storeChanged()
    try await scene.rest()
    #expect(recognizer.names.count == 3)
}

/// Unlike `processNow`, it neither asks a missing model again nor works with low power.
@Test func storeChangedKeepsAllPauses() async throws {
    let library = try TestLibrary(), model = ModelStub(), saving = Mutex(false)
    let scene = library.scene(model: model, conditions: { MachineConditions(lowPowerMode: saving.withLock { $0 }, isHot: false) })
    model.setProblem(.unreachable)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    let checks = model.checks
    for _ in 1...5 { await scene.engine.storeChanged(); try await scene.rest() }
    #expect(model.checks == checks)
    model.setProblem(nil)
    saving.withLock { $0 = true }
    try await scene.advance(by: 60)
    for _ in 1...5 { await scene.engine.storeChanged(); try await scene.rest() }
    #expect(model.requests.isEmpty)
    #expect(await scene.status == .waitingForConditions)
}
