import Foundation

/// Why the inbox is scanned.
public enum ScanTrigger: Sendable { case launch, wake, fileEvent, timer, user }

/// Says when to look at the inbox, never what is in it. Events can be missed, so every trigger
/// calls for a complete scan.
public protocol InboxWatcher: Sendable {
    /// Watches until the stream or the task that reads it ends. The first trigger is always
    /// `.launch` and comes at once.
    ///
    /// Of the triggers that arrive while nobody asks for one, only the first is kept. The scan
    /// that it leads to begins later than all of them.
    func triggers() -> AsyncStream<ScanTrigger>
}
