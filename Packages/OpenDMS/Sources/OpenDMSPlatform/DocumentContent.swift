import Foundation

/// What the bytes of a file say, whatever its name is. The only place for these rules, so that a
/// file is never accepted by the inbox and then called damaged when its text is read.
enum DocumentContent {
    /// A PDF may have a few other bytes first.
    static func isPDF(_ data: Data) -> Bool { data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil }

    /// True if the end is missing, although PDFKit or ImageIO may open the file without an error.
    ///
    /// For images, always false until the check of image ends is here.
    static func isCutOff(_ data: Data) -> Bool {
        isPDF(data) && data.suffix(1024).range(of: Data("%%EOF".utf8)) == nil
    }
}
