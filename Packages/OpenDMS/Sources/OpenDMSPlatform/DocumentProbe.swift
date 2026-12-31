import Foundation
import ImageIO
import OpenDMSCore
import PDFKit

/// Tries to open a file with PDFKit or ImageIO, without reading its text.
public struct DocumentProbe: ReadabilityProbe {
    private let access = CoordinatedAccess()

    public init() {}

    @concurrent public func opens(_ url: URL, as kind: FileKind) async -> Bool {
        // A copy in memory, so that nothing can change or load the file while it is examined.
        // This refuses placeholders.
        guard let data = try? await access.reduceContent(of: url, into: Data(), { $0.append(contentsOf: $1) })
        else { return false }
        return autoreleasepool { Self.isComplete(data, as: kind) }
    }

    /// The only place that decides whether content is a whole document.
    ///
    /// ImageIO opens half a JPEG, PNG or HEIC without an error, so for images this is not enough
    /// to notice a file that was cut off.
    static func isComplete(_ data: Data, as kind: FileKind) -> Bool {
        kind == .pdf ? isCompletePDF(data) : isImage(data)
    }

    private static func isCompletePDF(_ data: Data) -> Bool {
        // PDFKit opens some files although their end is missing.
        guard data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil, let document = PDFDocument(data: data)
        else { return false }
        // Without the password, nobody can say more. The file itself is fine.
        return document.isLocked || document.pageCount > 0 && document.page(at: document.pageCount - 1) != nil
    }

    /// Whatever the format, because photos are often HEIC files with the name of a JPEG.
    private static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { return false }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyPixelWidth] != nil
    }
}
