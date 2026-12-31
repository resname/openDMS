import CoreServices
import Foundation

/// Reports file events in a folder. An event only says that something changed.
final class FolderWatcher {
    private final class Handler {
        let onEvent: () -> Void
        init(_ onEvent: @escaping () -> Void) { self.onEvent = onEvent }
    }

    private let stream: FSEventStreamRef

    /// Returns `nil` if macOS does not deliver events for this folder.
    init?(folder: URL, queue: DispatchQueue, onEvent: @escaping () -> Void) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(Handler(onEvent)).toOpaque(), retain: nil,
            release: { Unmanaged<Handler>.fromOpaque($0!).release() }, copyDescription: nil
        )
        let created = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in Unmanaged<Handler>.fromOpaque(info!).takeUnretainedValue().onEvent() },
            &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        )
        guard let created else { return nil }
        stream = created
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
