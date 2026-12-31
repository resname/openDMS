/// Where a file or folder is, without an absolute path.
///
/// A renamed folder keeps its ID, so the locations of its documents stay valid.
public enum Location: Hashable, Codable, Sendable {
    /// Directly in the inbox.
    case inbox(name: String)
    /// `path` is relative to the folder, for example `2025/Name.pdf`.
    case folder(FolderID, path: String)
    /// `path` is relative to the library. For folder renames, and for files outside any configured folder.
    case library(path: String)
}
