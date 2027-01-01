import AppKit
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// One after the other, because they measure time and share the notifications of the workspace.
@Suite(.serialized) struct FileEventWatcherTests {
    /// Disappears with the test.
    private final class Folder: Sendable {
        let url = URL.temporaryDirectory.appending(
            path: "FileEventWatcherTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
        func add(_ name: String) throws { try Data("content".utf8).write(to: url.appending(path: name)) }
    }

    /// The first trigger after `.launch`, or `nil` if there is none within the limit.
    ///
    /// - Parameter act: Runs after `.launch` was read, while the watcher already watches.
    private func trigger(
        from watcher: FileEventWatcher, within limit: Duration = .seconds(5), after act: () throws -> Void = {}
    ) async throws -> ScanTrigger? {
        let triggers = watcher.triggers()
        var iterator = triggers.makeAsyncIterator()
        try #require(await iterator.next() == .launch)
        try act()
        return await withTaskGroup(of: ScanTrigger?.self) { group in
            group.addTask { await triggers.first { _ in true } }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Whoever starts reading late still gets it, and first.
    @Test func theLaunchIsNeverLost() async throws {
        let folder = try Folder()
        let triggers = FileEventWatcher(inbox: folder.url, interval: 0.05).triggers()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        var iterator = triggers.makeAsyncIterator()
        #expect(await iterator.next() == .launch)
        // And what comes during a scan leads to another one. The new folder can also cause an event.
        let second = await iterator.next()
        #expect(second == .timer || second == .fileEvent)
    }

    /// Real file events. The temporary folder is below a symbolic link, like any path the user
    /// picks can be.
    @Test func onlyANewFileTriggersAScan() async throws {
        let folder = try Folder()
        // Otherwise the event could be that of the new folder.
        try await Task.sleep(for: .seconds(2))
        #expect(try await trigger(from: FileEventWatcher(inbox: folder.url), within: .seconds(2)) == nil)
        #expect(try await trigger(from: FileEventWatcher(inbox: folder.url)) { try folder.add("a.pdf") } == .fileEvent)
    }

    @Test func theTimerTriggersAScanWithoutAnyEvent() async throws {
        let folder = try Folder()
        try await Task.sleep(for: .seconds(2))
        #expect(try await trigger(from: FileEventWatcher(inbox: folder.url, interval: 0.2)) == .timer)
    }

    @Test func wakingUpTriggersAScan() async throws {
        let folder = try Folder()
        try await Task.sleep(for: .seconds(2))
        #expect(try await trigger(from: FileEventWatcher(inbox: folder.url)) {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        } == .wake)
    }

    private final class Marker: Sendable {}

    /// Without file events, for example because macOS refuses them, the timer still works. At
    /// the end nothing stays behind.
    @Test(arguments: [true, false])
    func aWatchCleansUpAfterItself(hasEvents: Bool) async throws {
        let folder = try Folder(), seen = Mutex<[ScanTrigger]>([])
        weak var released: Marker?
        func watch() -> InboxWatch {
            let marker = Marker()
            released = marker
            return InboxWatch(folder.url, interval: 0.1, startEvents: { hasEvents && FSEventStreamStart($0) }) { trigger in
                withExtendedLifetime(marker) { seen.withLock { $0.append(trigger) } }
            }
        }
        func hasSeen(_ trigger: ScanTrigger) -> Bool { seen.withLock { $0.contains(trigger) } }
        let running = watch()
        try folder.add("a.pdf")
        for _ in 0..<250 where !hasSeen(.timer) || hasEvents && !hasSeen(.fileEvent) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(hasSeen(.timer) && hasSeen(.fileEvent) == hasEvents && released != nil)
        running.stop()
        for _ in 0..<250 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(released == nil)
    }

    @Test func switchesAutomaticDownloadsOffForTheProcess() {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, before = getiopolicy_np(type, IOPOL_SCOPE_PROCESS)
        defer { setiopolicy_np(type, IOPOL_SCOPE_PROCESS, before) }
        // Whatever it was, it has to change.
        #expect(setiopolicy_np(type, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_ON) == 0)
        #expect(DatalessPolicy.disableAutomaticDownloads())
        #expect(getiopolicy_np(type, IOPOL_SCOPE_PROCESS) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }
}
