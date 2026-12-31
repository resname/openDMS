import AppKit
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// A folder that disappears with the test.
private final class Folder: Sendable {
    let url = URL.temporaryDirectory.appending(
        path: "FileEventWatcherTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func add(_ name: String) throws { try Data("content".utf8).write(to: url.appending(path: name)) }
}

/// Reads triggers until the wanted one comes. The first `.launch` runs `prepare`.
private func arrives(
    _ wanted: ScanTrigger, from watcher: FileEventWatcher, within limit: Duration = .seconds(5),
    after prepare: @escaping @Sendable () throws -> Void = {}
) async throws -> Bool {
    try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await trigger in watcher.triggers() {
                if trigger == .launch { try prepare() }
                if trigger == wanted { return true }
            }
            return false
        }
        group.addTask {
            try await Task.sleep(for: limit)
            return false
        }
        defer { group.cancelAll() }
        return try await group.next() ?? false
    }
}

@Test func theFirstTriggerComesAtOnce() async throws {
    let folder = try Folder()
    var triggers = FileEventWatcher(inbox: folder.url).triggers().makeAsyncIterator()
    #expect(await triggers.next() == .launch)
}

/// Real file events. The temporary folder is below a symbolic link, like any path the user picks can be.
@Test func aNewFileTriggersAScan() async throws {
    let folder = try Folder()
    // Otherwise the event could be that of the new folder.
    try await Task.sleep(for: .seconds(2))
    #expect(try await arrives(.fileEvent, from: FileEventWatcher(inbox: folder.url)) { try folder.add("a.pdf") })
}

@Test func theTimerTriggersAScanWithoutAnyEvent() async throws {
    let folder = try Folder()
    #expect(try await arrives(.timer, from: FileEventWatcher(inbox: folder.url, interval: 0.2)))
}

@Test func wakingUpTriggersAScan() async throws {
    let folder = try Folder()
    #expect(try await arrives(.wake, from: FileEventWatcher(inbox: folder.url)) {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    })
}

private final class Marker: Sendable {}

/// Without file events, for example because macOS refuses them, the timer still works. At the
/// end nothing stays behind.
@Test(arguments: [true, false])
func aWatchCleansUpAfterItself(hasEvents: Bool) async throws {
    let folder = try Folder(), timers = Mutex(0)
    weak var released: Marker?
    func watch() -> InboxWatch {
        let marker = Marker()
        released = marker
        return InboxWatch(folder.url, interval: 0.1, startEvents: { hasEvents && FSEventStreamStart($0) }) { trigger in
            withExtendedLifetime(marker) { if trigger == .timer { timers.withLock { $0 += 1 } } }
        }
    }
    let running = watch()
    for _ in 0..<250 where timers.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(timers.withLock { $0 } >= 2 && released != nil)
    running.stop()
    for _ in 0..<250 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(released == nil)
}

@Test func switchesAutomaticDownloadsOffForTheProcess() {
    let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, before = getiopolicy_np(type, IOPOL_SCOPE_PROCESS)
    defer { setiopolicy_np(type, IOPOL_SCOPE_PROCESS, before) }
    #expect(DatalessPolicy.disableAutomaticDownloads())
    #expect(getiopolicy_np(type, IOPOL_SCOPE_PROCESS) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
}
