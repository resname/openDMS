import Foundation

/// One move, written before it happens.
public struct JournalEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case filing, correction, undo, folderRename }
    public enum Trigger: String, Codable, Sendable { case user, automatic }
    public enum State: String, Codable, Sendable { case planned, done, notMoved, failed }

    public let id: JournalID
    public var sequence: Int64
    public let kind: Kind
    public let trigger: Trigger
    public let documentID: DocumentID?
    public let folderID: FolderID?
    public var source: Location
    public var target: Location
    public let fileID: UInt64
    public let size: Int64
    /// `nil` only for folder renames.
    public let sha256: String?
    /// The entry that this one takes back.
    public let undoes: JournalID?
    /// What the document was before this move. Only for moves that began in the library: if such a move is
    /// taken back or lost, name and metadata must still go together. Then `nil` means that nothing was known.
    public let previousMetadata: DocumentMetadata?
    public var state: State
    public let createdAt: Date
    public var finishedAt: Date?

    public init(
        id: JournalID, sequence: Int64, kind: Kind, trigger: Trigger, documentID: DocumentID?, folderID: FolderID?,
        source: Location, target: Location, fileID: UInt64, size: Int64, sha256: String?, undoes: JournalID?,
        previousMetadata: DocumentMetadata? = nil, state: State, createdAt: Date, finishedAt: Date?
    ) {
        self.id = id
        self.sequence = sequence
        self.kind = kind
        self.trigger = trigger
        self.documentID = documentID
        self.folderID = folderID
        self.source = source
        self.target = target
        self.fileID = fileID
        self.size = size
        self.sha256 = sha256
        self.undoes = undoes
        self.previousMetadata = previousMetadata
        self.state = state
        self.createdAt = createdAt
        self.finishedAt = finishedAt
    }
}
