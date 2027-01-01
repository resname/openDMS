import Foundation

/// Reads the text of a document, page by page.
public protocol TextRecognizer: Sendable {
    /// All pages in order, counted from 1. A page without text has an empty one, and
    /// one that could not be read well enough has `isComplete` false. Never downloads and never
    /// changes the file.
    ///
    /// Throws `FileStoreError` only if the file cannot be reached, `CancellationError`, and
    /// `TextRecognitionError` for everything else.
    func recognize(_ file: URL) async throws -> [PageText]
    /// Decides how long `recognize` may take. `nil` if nobody knows it.
    func pageCount(of file: URL) async throws -> Int?
}

extension TextRecognizer {
    public func pageCount(of file: URL) async throws -> Int? { nil }
}

public enum TextRecognitionError: Error, Equatable {
    /// Not a PDF or image, or its end is missing. A cut-off TIFF is not always noticed.
    case damaged
    case passwordProtected
    /// The content is only in iCloud, or another app keeps the file for now. Try again later.
    case notLocal
    /// The system could not process the page, for example for lack of memory. The file was
    /// read, so there is no reason to wait for it. A second attempt may work.
    case failed
}
