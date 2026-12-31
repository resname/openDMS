import Foundation

/// Why the inbox is scanned.
public enum ScanTrigger: Sendable { case launch, wake, fileEvent, timer, user }

/// Says when to look at the inbox, never what is in it. Events can be missed, so every trigger
/// calls for a complete scan.
public protocol InboxWatcher: Sendable {
    /// Watches until the stream or the task that reads it ends. The first trigger comes at once.
    ///
    /// While nobody asks for the next trigger, only the newest one is kept.
    func triggers() -> AsyncStream<ScanTrigger>
}
