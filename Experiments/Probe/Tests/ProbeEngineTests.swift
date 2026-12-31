import Foundation
import Testing

/// The engine with a real folder, a real clock and real file events.
struct ProbeEngineTests {
    private let folder: URL
    private let store: RunStore

    init() throws {
        let base = URL.temporaryDirectory.appending(path: "probe-engine-tests-\(UUID().uuidString)")
        folder = base.appending(path: "inbox")
        store = RunStore(directory: base.appending(path: "runs"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func value(_ label: String, in engine: ProbeEngine) async throws -> String {
        let text = try #require(await engine.report()).text
        let part = try #require(text.components(separatedBy: " | ").first { $0.hasPrefix(label + " ") })
        return String(part.dropFirst(label.count + 1))
    }

    @Test func timeAfterACrashDoesNotCount() async throws {
        let now = Date()
        var run = ProbeRun(number: 1, folderID: try FolderReader.id(of: folder), at: now - 3600)
        run.startWatching(at: now - 3600)
        run.scan(Listing(started: now - 3000, finished: now - 3000, entries: [], otherItems: 0), trigger: .launch)
        run.signOfLife(at: now - 3000)
        try store.save(run)  // The app dies here, without closing the run.
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))

        let engine = ProbeEngine(store: store, version: "1") { _ in }
        await engine.load(launchedAt: Date())
        try await engine.watch(folder, since: Date(), access: "test")
        #expect(try await value("files seen", in: engine) == "1")
        #expect(try await value("longest launch or wake to first seen", in: engine) == "1 s")
        await engine.close(at: Date())
    }

    @Test func aFileEventFindsANewFileAndQuittingSavesIt() async throws {
        let engine = ProbeEngine(store: store, version: "1") { _ in }
        await engine.load(launchedAt: Date())
        try await engine.watch(folder, since: Date(), access: "test")
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))
        for _ in 0..<100 where try await value("files seen", in: engine) == "0" {
            try await Task.sleep(for: .milliseconds(100))
        }
        await engine.close(at: Date())
        let run = try #require(try store.loadLast())
        #expect(run.files.map(\.firstSeenBy) == [.event])
        #expect(run.lines.last?.event == "app closed")
        #expect(!run.isActive)
    }

    @Test func aNewRunKeepsTheOldOne() async throws {
        let engine = ProbeEngine(store: store, version: "1") { _ in }
        try await engine.watch(folder, since: Date(), access: "test")
        await engine.startNewRun()
        await engine.close(at: Date())
        #expect(store.lastNumber == 2)
        #expect(FileManager.default.fileExists(atPath: store.directory.appending(path: "run-1.json").path))
    }

    @Test func anUnreadableFolderIsAnErrorAndLosesNothing() async throws {
        let engine = ProbeEngine(store: store, version: "1") { _ in }
        try await engine.watch(folder, since: Date(), access: "test")
        await #expect(throws: (any Error).self) {
            try await engine.watch(folder.appending(path: "missing"), since: Date(), access: "test")
        }
        #expect(await engine.report()?.run == 1)
        await engine.close(at: Date())
    }
}
