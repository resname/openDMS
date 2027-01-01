import Foundation

public enum DocumentState: String, CaseIterable, Codable, Sendable {
    case waitingForICloud, pending, review, filed, leftInInbox, missing, unsupported
}

public struct Document: Codable, Equatable, Sendable {
    public let id: DocumentID
    public var state: DocumentState
    public var location: Location
    public var originalName: String
    public var fileID: UInt64
    public var size: Int64
    public var sha256: String?
    /// When the file was last changed, as it was when its checksum was computed. Another date only means
    /// that somebody has to look again. To be set together with the checksum, `nil` if it is not known.
    public var modified: Date?
    public var reasons: [ReviewReason]
    public var metadata: DocumentMetadata?
    public var folderID: FolderID?
    public var receivedAt: Date
    public var filedAt: Date?
    /// The last entry of the journal when the user said that the file in the place of this document is the right
    /// one. Every move until then was about the file before it, see `UndoService.undoableEntry`.
    public var fileChosenAfter: Int64?

    public init(
        id: DocumentID, state: DocumentState, location: Location, originalName: String, fileID: UInt64, size: Int64,
        sha256: String?, modified: Date? = nil, reasons: [ReviewReason], metadata: DocumentMetadata?, folderID: FolderID?,
        receivedAt: Date, filedAt: Date?, fileChosenAfter: Int64? = nil
    ) {
        self.id = id
        self.state = state
        self.location = location
        self.originalName = originalName
        self.fileID = fileID
        self.size = size
        self.sha256 = sha256
        self.modified = modified
        self.reasons = reasons
        self.metadata = metadata
        self.folderID = folderID
        self.receivedAt = receivedAt
        self.filedAt = filedAt
        self.fileChosenAfter = fileChosenAfter
    }
}
