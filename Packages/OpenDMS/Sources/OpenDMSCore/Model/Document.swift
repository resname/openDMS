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
    public var reasons: [ReviewReason]
    public var metadata: DocumentMetadata?
    public var folderID: FolderID?
    public var receivedAt: Date
    public var filedAt: Date?

    public init(
        id: DocumentID, state: DocumentState, location: Location, originalName: String, fileID: UInt64, size: Int64,
        sha256: String?, reasons: [ReviewReason], metadata: DocumentMetadata?, folderID: FolderID?,
        receivedAt: Date, filedAt: Date?
    ) {
        self.id = id
        self.state = state
        self.location = location
        self.originalName = originalName
        self.fileID = fileID
        self.size = size
        self.sha256 = sha256
        self.reasons = reasons
        self.metadata = metadata
        self.folderID = folderID
        self.receivedAt = receivedAt
        self.filedAt = filedAt
    }
}
