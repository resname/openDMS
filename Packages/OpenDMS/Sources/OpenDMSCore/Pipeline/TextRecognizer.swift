import Foundation

/// Reads the text of a document, page by page.
public protocol TextRecognizer: Sendable {
    /// All pages in order, counted from 1. A page without text has an empty one. Never
    /// downloads and never changes the file.
    ///
    /// Throws `TextRecognitionError` if the document itself is the problem, `FileStoreError`
    /// if the file cannot be reached, and `CancellationError`.
    func recognize(_ file: URL) async throws -> [PageText]
}

public enum TextRecognitionError: Error, Equatable {
    /// Not a PDF or image, or not complete.
    case damaged
    case passwordProtected
    /// The content is only in iCloud, or another app keeps the file for now. Try again later.
    case notLocal
}
