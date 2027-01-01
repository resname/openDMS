import Foundation

/// A file in the inbox that cannot be processed yet.
public struct WaitingFile: Equatable, Sendable {
    public enum Cause: String, Codable, Sendable {
        /// Its content is only in iCloud.
        case iCloud
        /// It changes again and again, or another app keeps it.
        case otherApp
        /// The system says nothing about it.
        case unreadable
    }

    public let name: String
    /// 0 if it is not known.
    public let fileID: UInt64
    public let cause: Cause
    /// By the clock on the wall, so that it also counts while the app is closed.
    public let since: Date

    public init(name: String, fileID: UInt64, cause: Cause, since: Date) {
        self.name = name
        self.fileID = fileID
        self.cause = cause
        self.since = since
    }
}
