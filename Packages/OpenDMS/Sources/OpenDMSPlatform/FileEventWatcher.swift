import AppKit
import CoreServices
import OpenDMSCore
import os

/// Triggers a scan at the start, after a file event in the inbox, after the Mac woke up, and
/// every ten minutes. All of them stand on their own, because none is certain to arrive.
///
/// While it watches, macOS does not slow the app down in the background. The Mac may still sleep.
public struct FileEventWatcher: InboxWatcher {
    private let inbox: URL
    private let interval: TimeInterval

    /// - Parameter inbox: The app needs access to it before it asks for `triggers`.
    public init(inbox: URL) { self.init(inbox: inbox, interval: 10 * 60) }

    /// - Parameter interval: In seconds. Shorter in tests.
    init(inbox: URL, interval: TimeInterval) {
        self.inbox = inbox
        self.interval = interval
    }

    public func triggers() -> AsyncStream<ScanTrigger> {
        // One is enough, because each calls for a complete scan. Keeping the oldest one means
        // that `.launch` is never lost.
        AsyncStream(bufferingPolicy: .bufferingOldest(1)) { continuation in
            continuation.yield(.launch)
            // Runs before anybody can read `.launch`, so nothing arrives unnoticed in between.
            let watch = InboxWatch(inbox, interval: interval) { continuation.yield($0) }
            continuation.onTermination = { _ in watch.stop() }
        }
    }
}

/// Runs from `init` to `stop`.
///
/// Unchecked, because its parts are not marked as sendable. They are set once and only used
/// again in `stop`.
final class InboxWatch: @unchecked Sendable {
    private final class Handler {
        let onTrigger: @Sendable (ScanTrigger) -> Void
        init(_ onTrigger: @escaping @Sendable (ScanTrigger) -> Void) { self.onTrigger = onTrigger }
    }

    private let queue = DispatchQueue(label: "InboxWatch", qos: .utility)
    /// `nil` if macOS does not deliver file events.
    private let events: FSEventStreamRef?
    private let timer: any DispatchSourceTimer
    private let wake: any NSObjectProtocol
    private let activity: any NSObjectProtocol

    /// - Parameter startEvents: Replaced in tests.
    init(
        _ inbox: URL, interval: TimeInterval, startEvents: (FSEventStreamRef) -> Bool = FSEventStreamStart,
        onTrigger: @escaping @Sendable (ScanTrigger) -> Void
    ) {
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching the inbox")
        events = Self.events(in: inbox, on: queue, start: startEvents, Handler(onTrigger))
        if events == nil {
            Logger(subsystem: "openDMS", category: "inbox").error("No file events. Other triggers still work.")
        }
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in onTrigger(.wake) }
        timer = DispatchSource.makeTimerSource(queue: queue)
        // Not by the clock on the wall, which can be set back. This one stands still while the Mac
        // sleeps, but then `wake` follows.
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 50)))
        timer.setEventHandler { onTrigger(.timer) }
        timer.resume()
    }

    /// Call it exactly once.
    func stop() {
        // Behind an event that is being delivered at this moment.
        queue.async { [self] in
            timer.cancel()
            NSWorkspace.shared.notificationCenter.removeObserver(wake)
            if let events {
                FSEventStreamStop(events)
                FSEventStreamInvalidate(events)
                FSEventStreamRelease(events)
            }
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private static func events(
        in folder: URL, on queue: DispatchQueue, start: (FSEventStreamRef) -> Bool, _ handler: Handler
    ) -> FSEventStreamRef? {
        // The stream keeps the handler and releases it at its own end.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(handler).toOpaque(), retain: nil,
            release: { Unmanaged<Handler>.fromOpaque($0!).release() }, copyDescription: nil)
        let events = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in Unmanaged<Handler>.fromOpaque(info!).takeUnretainedValue().onTrigger(.fileEvent) },
            &context, [folder.path(percentEncoded: false)] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot))
        guard let events else { return nil }
        FSEventStreamSetDispatchQueue(events, queue)
        if start(events) { return events }
        FSEventStreamInvalidate(events)
        FSEventStreamRelease(events)
        return nil
    }
}
