import Foundation
import Synchronization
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

    /// A run of an app that saw an empty folder and died 50 minutes ago.
    private func saveCrashedRun() throws {
        let now = Date()
        var run = ProbeRun(number: 1, folderID: try FolderReader.id(of: folder), at: now - 3600)
        run.startWatching(at: now - 3600)
        run.scan(Listing(started: now - 3000, finished: now - 3000, entries: [], otherItems: 0), trigger: .launch)
        run.signOfLife(at: now - 3000)
        try store.save(run)
    }

    private func value(_ label: String, in engine: ProbeEngine) async throws -> String {
        let text = try #require(await engine.report()).text.trimmingCharacters(in: .newlines)
        let part = try #require(text.components(separatedBy: " | ").first { $0.hasPrefix(label + " ") })
        return String(part.dropFirst(label.count + 1))
    }

    @Test func timeAfterACrashDoesNotCount() async throws {
        try saveCrashedRun()
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))

        let engine = ProbeEngine(store: store, version: "1") { _ in }
        await engine.load(launchedAt: Date())
        await engine.watchRestored(folder, since: Date())
        #expect(try await value("files seen", in: engine) == "1")
        #expect(try await value("longest launch or wake to first seen", in: engine) == "1 s")
        await engine.close(at: Date())
    }

    @Test func aFileEventFindsANewFileAndQuittingSavesIt() async throws {
        let engine = ProbeEngine(store: store, version: "1") { _ in }
        await engine.load(launchedAt: Date())
        await engine.watchRestored(folder, since: Date())
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))
        try await waitUntil { try await value("files seen", in: engine) == "1" }
        await engine.close(at: Date())
        let run = try #require(try store.loadLast())
        #expect(run.files.map(\.firstSeenBy) == [.event])
        #expect(run.lines.last?.event == "app closed")
        #expect(!run.isActive)
    }

    @Test func aNewRunKeepsTheOldOne() async throws {
        let engine = ProbeEngine(store: store, version: "1") { _ in }
        await engine.watchRestored(folder, since: Date())
        await engine.startNewRun()
        await engine.close(at: Date())
        #expect(store.lastNumber == 2)
        #expect(FileManager.default.fileExists(atPath: store.directory.appending(path: "run-1.json").path))
    }

    @Test func choosingAnUnreadableFolderChangesNothing() async throws {
        let snapshots = Snapshots()
        let engine = ProbeEngine(store: store, version: "1") { snapshots.add($0) }
        try await engine.watchChosen(folder)
        await #expect(throws: (any Error).self) {
            try await engine.watchChosen(folder.appending(path: "missing"))
        }
        #expect(snapshots.last?.access == .granted("Access granted (folder is NOT in iCloud Drive)"))
        // The first folder is still watched.
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))
        try await waitUntil { try await value("files seen", in: engine) == "1" }
        #expect(await engine.report()?.run == 1)
        await engine.close(at: Date())
    }

    @Test func aFolderThatIsNotReadableAtLaunchIsTriedAgain() async throws {
        try saveCrashedRun()
        let away = folder.deletingLastPathComponent().appending(path: "away")
        try FileManager.default.moveItem(at: folder, to: away)
        let snapshots = Snapshots()
        let engine = ProbeEngine(store: store, version: "2") { snapshots.add($0) }
        await engine.load(launchedAt: Date())
        await engine.watchRestored(folder, since: Date() - 40)
        // The window becoming active is not a wake and must not restart the clock.
        await engine.macWakesUp(at: Date())
        #expect(snapshots.last?.access == .notReadableYet)
        #expect(snapshots.last?.folderProblem != nil)

        try Data("x".utf8).write(to: away.appending(path: "a.pdf"))
        try FileManager.default.moveItem(at: away, to: folder)
        try await waitUntil { snapshots.last?.access == .granted("Access restored (folder is NOT in iCloud Drive)") }
        #expect(snapshots.last?.folderProblem == nil)
        #expect(snapshots.last?.run == 1)
        #expect(try await value("files seen", in: engine) == "1")
        #expect(try await value("first seen by", in: engine) == "launch 1, wake 0, event 0, timer 0")
        // The time without a readable folder counts as waiting since launch.
        let waited = try await value("longest launch or wake to first seen", in: engine)
        #expect(try #require(Int(waited.dropLast(2))) >= 40)
        await engine.close(at: Date())
    }

    @Test func missingFileEventsAreReportedAndTheProbeKeepsRunning() async throws {
        let engine = ProbeEngine(store: store, version: "1", startEvents: { _ in false }) { _ in }
        try await engine.watchChosen(folder)
        #expect(try #require(await engine.report()).text.contains("no file events from macOS"))
        #expect(try await value("problems", in: engine) == "1")
        try Data("x".utf8).write(to: folder.appending(path: "a.pdf"))
        try await waitUntil { try await value("arrived but not seen yet", in: engine) == "1" }
        #expect(try await value("files seen", in: engine) == "0")
        await engine.close(at: Date())
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Timed out")
    }
}

private final class Snapshots: Sendable {
    private let all = Mutex<[Snapshot]>([])
    func add(_ snapshot: Snapshot) { all.withLock { $0.append(snapshot) } }
    var last: Snapshot? { all.withLock { $0.last } }
}
