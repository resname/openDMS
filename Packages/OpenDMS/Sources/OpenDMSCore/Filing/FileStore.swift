import Foundation

public enum FileKind: String, Codable, Sendable { case pdf, jpeg, png, heic, tiff }

/// What the file system says about one item, without opening it.
///
/// A symbolic link describes itself, never what it points to.
public struct FileEntry: Equatable, Sendable {
    /// File URLs hold names in decomposed Unicode. Compose a name before storing it or
    /// comparing it anywhere but in Swift.
    public let url: URL
    public let fileID: UInt64
    public let size: Int64
    public let modified: Date
    /// Set only for regular files of a supported type. Folders, packages, symbolic links
    /// and Finder aliases have none, whatever their name says.
    public let kind: FileKind?
    /// Also true for packages. False for a symbolic link to a folder.
    public let isDirectory: Bool
    public let isHidden: Bool
    /// False for a placeholder whose content is only in iCloud.
    public let isLocal: Bool
    public let hasConflict: Bool

    public init(
        url: URL, fileID: UInt64, size: Int64, modified: Date, kind: FileKind?,
        isDirectory: Bool, isHidden: Bool, isLocal: Bool, hasConflict: Bool
    ) {
        self.url = url
        self.fileID = fileID
        self.size = size
        self.modified = modified
        self.kind = kind
        self.isDirectory = isDirectory
        self.isHidden = isHidden
        self.isLocal = isLocal
        self.hasConflict = hasConflict
    }
}

public enum FileStoreError: Error, Equatable {
    /// The target exists. Nothing was moved.
    case nameTaken
    /// The source is missing, or the folder of the target. The system does not say which,
    /// so ask `FileStore.entry(at:)` for both.
    case notFound
    /// The content, or a folder on the way, is only in iCloud, or another app keeps the file for
    /// now. Always means: try again later.
    case notLocal
    /// The volume cannot refuse to replace a file. There is no other way of moving.
    case exclusiveRenameUnsupported
    case noSpace
    case accessLost
    /// An error number of the system, or the code of a `CocoaError` (256 and above).
    case other(Int32)
}

/// The only access to files in inbox and library. It has no function that deletes,
/// overwrites or edits a file. All methods throw `FileStoreError`.
public protocol FileStore: Sendable {
    /// All items of one level, hidden ones included, in no particular order. Never
    /// downloads, and does not follow `directory` if it is a symbolic link.
    func list(_ directory: URL) throws -> [FileEntry]
    /// The names of what `list` returns. Unlike `list`, it does not fail because of a single item
    /// that cannot be read, so the caller can ask for each one with `entry(at:)`.
    func names(in directory: URL) throws -> [String]
    /// `nil` if nothing is there. Never downloads. Does not follow a link at the end of `url`.
    func entry(at url: URL) throws -> FileEntry?
    /// Asks iCloud for the content and returns at once. For a folder, only for what is directly in
    /// it, without the content of these items.
    func requestDownload(_ url: URL) throws
    /// Reads the content through a file coordinator. Throws `.notLocal` for a placeholder, and if
    /// another app keeps the file for 30 seconds or the task is cancelled before the read begins.
    func sha256(of url: URL) async throws -> String
    /// Moves or renames a file or folder and never replaces anything. After an error,
    /// nothing was moved. The target gets its name in composed Unicode.
    ///
    /// `.notFound` can mean the source or the folder of the target.
    ///
    /// Success alone does not prove that the file is at `to`. The coordinator can hand in
    /// another target if something moved meanwhile, and a move onto its own path succeeds
    /// without moving anything. Confirm the result with `entry(at:)` and the file ID.
    ///
    /// It may not be on the disk yet, see `flush`.
    func moveExclusively(from: URL, to: URL) async throws
    /// Creates one folder. Throws `.nameTaken` if something has the name, and `.notFound`
    /// if the folder around it is missing.
    func createDirectory(_ url: URL) throws
    /// Puts files and folders on the disk, as far as the system can. For a finished move, these
    /// are the item, both folders, and new folders around them with the one that contains them.
    ///
    /// Changes and downloads nothing and skips what is not there. After an error, the others
    /// are on the disk all the same. Apple documents this for files and says nothing about
    /// moves, so it is no guarantee.
    ///
    /// - Parameter items: All on one volume.
    func flush(_ items: [URL]) async throws
    func sameVolume(_ a: URL, _ b: URL) throws -> Bool
}

extension FileStore {
    /// The folder that has to be downloaded first if a call for `url` throws `.notLocal`: the
    /// outermost placeholder on the way, or `url` itself. `nil` if there is none.
    func placeholder(onTheWayTo url: URL) throws -> URL? {
        var url = url
        while true {
            do {
                return try entry(at: url)?.isLocal == false ? url : nil
            } catch FileStoreError.notLocal where url.pathComponents.count > 1 {
                // Something further out is a placeholder too.
                url.deleteLastPathComponent()
            }
        }
    }
}
