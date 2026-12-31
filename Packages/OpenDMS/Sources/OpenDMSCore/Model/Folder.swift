/// A configured folder of the library.
public struct Folder: Codable, Equatable, Sendable {
    public let id: FolderID
    /// Relative to the library.
    public var path: String
    public var fileID: UInt64?
    public var details: String
    public var subfolderPerYear: Bool
    public var isActive: Bool

    public init(id: FolderID, path: String, fileID: UInt64?, details: String, subfolderPerYear: Bool, isActive: Bool) {
        self.id = id
        self.path = path
        self.fileID = fileID
        self.details = details
        self.subfolderPerYear = subfolderPerYear
        self.isActive = isActive
    }
}
