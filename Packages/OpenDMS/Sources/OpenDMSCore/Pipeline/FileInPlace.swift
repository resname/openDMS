import Foundation

/// The file that is in the place of a document now, for the question whether it is the right one.
///
/// This is also what the user has seen: `ReviewService.useFile` takes no other file and no other content.
public struct FileInPlace: Equatable, Sendable {
    public let documentID: DocumentID
    /// Below the library.
    public let path: String
    /// Other documents with exactly this content. Most often, the user has copied one of them here.
    public let sameContentAs: [DocumentID]
    let file: FileEntry
    let sha256: String

    /// To show it in Finder.
    public var url: URL { file.url }
    public var name: String { file.url.lastPathComponent.precomposedStringWithCanonicalMapping }
    /// In bytes.
    public var size: Int64 { file.size }
    /// When it was last changed.
    public var modified: Date { file.modified }
}
