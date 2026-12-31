import Foundation
import Testing

struct FolderWatcherTests {
    private final class Marker {}

    /// The case that E5 has to detect. Cleaning up twice crashed here once.
    @Test func aFailedStartIsReportedAndCleanedUpOnce() async throws {
        let queue = DispatchQueue(label: "watcher-test")
        weak var released: Marker?
        do {
            let marker = Marker()
            released = marker
            let watcher = FolderWatcher(folder: .temporaryDirectory, queue: queue, start: { _ in false }) {
                _ = marker
            }
            #expect(watcher == nil)
        }
        for _ in 0..<50 where released != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(released == nil)
    }
}
