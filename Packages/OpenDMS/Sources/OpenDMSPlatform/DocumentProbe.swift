import Foundation
import ImageIO
import OpenDMSCore
import PDFKit

/// Tries to open a file with PDFKit or ImageIO, without reading its text.
public struct DocumentProbe: ReadabilityProbe {
    private let access: CoordinatedAccess

    public init() { self.init(access: CoordinatedAccess()) }
    init(access: CoordinatedAccess) { self.access = access }

    /// - Parameter kind: Does not matter. The content decides, not the name, as it does when the
    ///   text is read. Photos are often HEIC files with the name of a JPEG.
    @concurrent public func opens(
        _ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void
    ) async throws -> Bool {
        let data: Data
        do {
            // A copy in memory, so that nothing can change or load the file while it is examined.
            data = try await access.reduceContent(of: url, into: Data()) { $0.append(contentsOf: $1) }
        } catch let error as FileStoreError where error != .notLocal {
            return false
        }
        if DocumentContent.isCutOff(data) { return false }
        try beforeParsing()
        return autoreleasepool { DocumentContent.isPDF(data) ? Self.isPDF(data) : Self.isImage(data) }
    }

    private static func isPDF(_ data: Data) -> Bool {
        guard let document = PDFDocument(data: data) else { return false }
        // Without the password, nobody can say more. The file itself is fine.
        return document.isLocked || document.pageCount > 0 && document.page(at: document.pageCount - 1) != nil
    }

    private static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { return false }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyPixelWidth] != nil
    }
}
