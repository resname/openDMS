import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// One file that another app keeps or that changes for ever must neither stop the others nor wait in silence.

/// Files that another app keeps, and how often somebody has waited for them.
private final class Held: Sendable {
    private let names: Mutex<Set<String>>
    private let asked = Mutex<[String]>([])
    /// Somebody has waited for two files in the same scan.
    let hasWaitedTwice = Mutex(false)
    private let waits = Mutex(0)
    let engine = Mutex<Engine?>(nil)
    var count: Int { asked.withLock { $0.count } }

    init(_ names: Set<String>) { self.names = Mutex(names) }
    func release() { names.withLock { $0 = [] } }

    func files(_ base: any FileStore) -> HookedFiles {
        HookedFiles(base, before: { [self] call in
            let name = call.url.lastPathComponent
            if call.name == .names { waits.withLock { $0 = 0 } }
            guard call.name == .sha256, names.withLock({ $0.contains(name) }) else { return }
            asked.withLock { $0.append(name) }
            if waits.withLock({ $0 += 1; return $0 > 1 }) { hasWaitedTwice.withLock { $0 = true } }
            // The real store waits 30 seconds, and something happens in the inbox in the meantime.
            if let engine = engine.withLock({ $0 }) { Task(priority: .high) { await engine.triggered(.fileEvent) } }
            throw FileStoreError.notLocal
        })
    }
}

@Test(arguments: [false, true])
func aHeldFileInReviewDoesNotStopTheOthers(withEvents: Bool) async throws {
    let library = try TestLibrary(), held = Held(["a.pdf", "b.pdf"]), model = ModelStub()
    for name in ["a.pdf", "b.pdf", "c.pdf"] {
        _ = try await library.addDocument(at: .inbox(name: name), content: letter(1), state: .review)
    }
    // Somebody has edited it, and only its checksum can say so.
    try Data(letter(2).utf8).write(to: library.inbox.appending(path: "c.pdf"))
    try library.addFile("_Inbox/new.pdf", letter(3))
    let scene = library.scene(files: held.files(library.files), model: model)
    if withEvents { held.engine.withLock { $0 = scene.engine } }
    try await scene.start()
    for _ in 1...10 { try await scene.advance(by: 5) }
    #expect(Set(model.requests.map(\.documentText)) == [letter(2), letter(3)])
    #expect(held.count == 2)
    // After 1, 5 and 30 minutes, although there are file events.
    for _ in 1...37 { try await scene.advance(by: 60); try await scene.look() }
    #expect(held.count == 8)
    #expect(try scene.document("a.pdf").state == .review && !held.hasWaitedTwice.withLock { $0 })

    held.release()
    try Data(letter(4).utf8).write(to: library.inbox.appending(path: "a.pdf"))
    try await scene.look()
    #expect(model.requests.count == 3)
}

/// Something in the inbox changes all the time, for example while many scans arrive.
@Test func processesADocumentBetweenTwoScans() async throws {
    let library = try TestLibrary(), inbox = library.inbox, model = ModelStub(), engine = Mutex<Engine?>(nil)
    let files = HookedFiles(library.files, before: { call in
        guard call.name == .names, call.url == inbox, let engine = engine.withLock({ $0 }) else { return }
        // Arrives before the scan is over.
        let hasArrived = DispatchSemaphore(value: 0)
        Task.detached(priority: .high) {
            await engine.triggered(.fileEvent)
            hasArrived.signal()
        }
        hasArrived.wait()
    })
    let scene = library.scene(files: files, model: model)
    for number in 1...3 { try library.addFile("_Inbox/\(number).pdf", letter(number)) }
    try await scene.start()
    scene.time.advance(by: 5)
    engine.withLock { $0 = scene.engine }
    await scene.engine.triggered(.fileEvent)
    try await until("all are read") { try library.store.documents(in: [.review]).count == 3 }
    engine.withLock { $0 = nil }
    await scene.engine.stop()
}

/// Every save makes a new file with another ID.
@Test func tellsOfAFileThatIsSavedAgainAndAgain() async throws {
    let library = try TestLibrary(), scene = library.scene(), file = library.inbox.appending(path: "Scan 1.pdf")
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    let start = scene.time.now
    for number in 1...70 {
        #expect(try await scene.engine.notices() == [])
        try Data(letter(number).utf8).write(to: file, options: .atomic)
        await scene.engine.triggered(.fileEvent)
        try await scene.advance(by: 4)
        try Data(letter(number).utf8).write(to: file, options: .atomic)
        await scene.engine.triggered(.fileEvent)
        try await scene.advance(by: 4)
    }
    for number in 71...80 {
        try Data(letter(number).utf8).write(to: file, options: .atomic)
        await scene.engine.triggered(.fileEvent)
        try await scene.advance(by: 4)
    }
    let notices = try await scene.engine.notices()
    guard case .fileWaits(let waiting) = notices.first, notices.count == 1 else { Issue.record("\(notices)"); return }
    #expect(waiting.name == "Scan 1.pdf" && waiting.cause == .otherApp && waiting.since == start)
    try await scene.advance(by: 5)
    #expect(try await scene.engine.notices() == [])
    #expect(try scene.document("Scan 1.pdf").state == .review)
}

/// Nobody can say whether it was moved into a folder that cannot be read.
@Test func tellsOfADocumentThatCannotBeFound() async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model)
    model.setProblem(.notDownloaded)
    try library.addFolder("Private")
    let file = try library.addFile("_Inbox/gone.pdf", letter())
    library.files.state.withLock { $0.unreadable = ["Private"] }
    try await scene.start()
    try await scene.advance(by: 5)
    try FileManager.default.removeItem(at: file)
    try await scene.look()
    #expect(try await scene.engine.notices() == [])
    try await scene.advance(by: 10 * 60)
    let notices = try await scene.engine.notices()
    guard case .fileWaits(let waiting) = notices.first, notices.count == 1 else { Issue.record("\(notices)"); return }
    #expect(waiting.name == "gone.pdf" && waiting.cause == .unreadable)
    #expect(try scene.document("gone.pdf").state == .pending)
    library.files.state.withLock { $0.unreadable = [] }
    try await scene.look()
    #expect(try scene.document("gone.pdf").state == .missing)
    #expect(try await scene.engine.notices() == [])
}
