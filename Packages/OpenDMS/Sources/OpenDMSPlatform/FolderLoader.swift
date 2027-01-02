import Foundation
import Synchronization

/// Makes iCloud load which items are in a folder, without the content of these items.
///
/// `FileManager.startDownloadingUbiquitousItem` does not say how far it goes for a folder. For a
/// program that reads the names, `NSFileProviderReplicatedExtension.h` describes that only this one
/// level is loaded.
final class FolderLoader: Sendable {
    /// Reading waits for iCloud, perhaps for a long time, so it gets a few threads of its own.
    private let queue = OperationQueue()
    private let waiting = Mutex<Set<String>>([])
    private let read: @Sendable (String) -> Void

    /// - Parameter read: Reads all names in a folder. Replaced in tests.
    init(read: @escaping @Sendable (_ path: String) -> Void = FolderLoader.readNames) {
        self.read = read
        queue.maxConcurrentOperationCount = 4
    }

    /// Returns at once. Whoever needs the names looks again later.
    func load(_ path: String) {
        guard waiting.withLock({ $0.insert(path).inserted }) else { return }
        queue.addOperation { [self] in
            defer { waiting.withLock { _ = $0.remove(path) } }
            let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, before = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
            guard before >= 0, setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON) == 0 else { return }
            defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, before) }
            read(path)
        }
    }

    private static func readNames(in path: String) {
        guard let stream = opendir(path) else { return }
        defer { closedir(stream) }
        while readdir(stream) != nil {}
    }
}
