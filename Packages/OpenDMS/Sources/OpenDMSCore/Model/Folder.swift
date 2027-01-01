/// A configured folder of the library.
public struct Folder: Codable, Equatable, Sendable {
    public let id: FolderID
    /// Relative to the library. Empty if nobody knows where the folder is. Then it is not active,
    /// and none of its documents has a place.
    public var path: String
    public var fileID: UInt64?
    public var details: String
    public var subfolderPerYear: Bool
    public var isActive: Bool
    /// Where the folder was when the app took it out of the list, because another one has its place
    /// now and its own directory is nowhere. The user is asked where it is. `nil` for all others,
    /// also for those that the user removed.
    public var lostPath: String?

    public init(
        id: FolderID, path: String, fileID: UInt64?, details: String, subfolderPerYear: Bool, isActive: Bool,
        lostPath: String? = nil
    ) {
        self.id = id
        self.path = path
        self.fileID = fileID
        self.details = details
        self.subfolderPerYear = subfolderPerYear
        self.isActive = isActive
        self.lostPath = lostPath
    }

    /// The model sees names on one line, and most volumes do not distinguish upper and lower case.
    func looksLike(_ path: String) -> Bool { self.path.onOneLine.lowercased() == path.onOneLine.lowercased() }
}
