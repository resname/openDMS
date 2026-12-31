import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import OpenDMSCore
import PDFKit
import UniformTypeIdentifiers
import Vision

/// Uses the text that a PDF page already contains, and reads all other pages with Vision.
public struct VisionTextRecognizer: TextRecognizer {
    private static let dotsPerInch = 300.0
    /// Limits pages of unusual size, such as posters.
    private static let maximumPageSide = 4000.0

    private let read: @Sendable (URL) async throws -> Data
    private let request: RecognizeTextRequest

    public init() {
        let access = CoordinatedAccess()
        // A copy in memory: the file can change, move or go back to iCloud while its pages
        // are read, and nothing may load it again.
        self.init { try await access.reduceContent(of: $0, into: Data()) { $0.append(contentsOf: $1) } }
    }

    /// - Parameter read: Returns the content of a file or throws `FileStoreError`. Replaced
    ///   in tests.
    init(read: @escaping @Sendable (URL) async throws -> Data) {
        self.read = read
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "de-DE"), Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = true
        self.request = request
    }

    @concurrent public func recognize(_ file: URL) async throws -> [PageText] {
        let data: Data
        do { data = try await read(file) } catch FileStoreError.notLocal { throw TextRecognitionError.notLocal }
        // The content decides, not the name. A PDF may have a few other bytes first.
        let isPDF = data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil
        return isPDF ? try await pagesOfPDF(data) : try await pagesOfImage(data)
    }

    // MARK: PDF

    private func pagesOfPDF(_ data: Data) async throws -> [PageText] {
        // PDFKit opens some files although their end is missing, and their last pages are blank.
        guard data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil, let document = PDFDocument(data: data)
        else { throw TextRecognitionError.damaged }
        if document.isLocked { throw TextRecognitionError.passwordProtected }
        guard document.pageCount > 0 else { throw TextRecognitionError.damaged }

        var pages: [PageText] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let content = try autoreleasepool { try Self.content(ofPage: index, in: document) }
            switch content {
            case .text(let text): pages.append(PageText(page: index + 1, text: text, source: .embedded))
            case .image(let image):
                pages.append(PageText(page: index + 1, text: try await text(in: image, .up), source: .ocr))
            }
        }
        return pages
    }

    private enum PageContent {
        case text(String)
        case image(CVPixelBuffer)
    }

    private static func content(ofPage index: Int, in document: PDFDocument) throws -> PageContent {
        guard let page = document.page(at: index) else { throw TextRecognitionError.damaged }
        if let text = page.string, TextLayerJudge.isUsable(text) { return .text(text) }

        // Without the rotation of the page, which PDFKit applies when it draws.
        var size = page.bounds(for: .cropBox).size
        if !page.rotation.isMultiple(of: 180) { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite
        else { throw TextRecognitionError.damaged }
        let scale = min(dotsPerInch / 72, maximumPageSide / max(size.width, size.height))
        return .image(try drawn(width: Int(size.width * scale), height: Int(size.height * scale)) {
            $0.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: $0)
        })
    }

    // MARK: Images

    private func pagesOfImage(_ data: Data) async throws -> [PageText] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { throw TextRecognitionError.damaged }
        // Only TIFF has pages. In other formats, further images are versions of the same photo.
        let isTIFF = CGImageSourceGetType(source) as String? == UTType.tiff.identifier
        let indices = isTIFF ? Array(0..<CGImageSourceGetCount(source)) : [CGImageSourceGetPrimaryImageIndex(source)]

        var pages: [PageText] = []
        for index in indices {
            try Task.checkCancellation()
            let (image, orientation) = try autoreleasepool { try Self.image(index, in: source) }
            pages.append(PageText(page: pages.count + 1, text: try await text(in: image, orientation), source: .ocr))
        }
        return pages
    }

    private static func image(
        _ index: Int, in source: CGImageSource
    ) throws -> (CVPixelBuffer, CGImagePropertyOrientation) {
        // Without the cache, the source would keep every page.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options)
        else { throw TextRecognitionError.damaged }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init)
        let buffer = try drawn(width: image.width, height: image.height) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return (buffer, orientation ?? .up)
    }

    // MARK: Recognition

    /// Draws on white paper. Vision also takes a `CGImage`, but then scales it on the graphics
    /// processor, which takes seconds for each page in a virtual machine. The buffer must not
    /// be an `IOSurface`: Vision can keep those for a long time after a page is done.
    private static func drawn(width: Int, height: Int, _ draw: (CGContext) -> Void) throws -> CVPixelBuffer {
        let width = max(width, 1), height = max(height, 1)
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        guard let buffer = created else { throw FileStoreError.other(ENOMEM) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw FileStoreError.other(ENOMEM) }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.saveGState()
        draw(context)
        context.restoreGState()
        // On perfectly white pages, Vision misses many short lines that stand alone, such as
        // the date of a letter. A little gray over everything prevents most of that.
        context.setFillColor(CGColor(gray: 0, alpha: 0.1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    /// One line of text for each line on the page, from top to bottom.
    private func text(in image: CVPixelBuffer, _ orientation: CGImagePropertyOrientation) async throws -> String {
        do {
            return try await request.perform(on: image, orientation: orientation).map(\.transcript).joined(separator: "\n")
        } catch {
            // Vision has an error of its own for a cancelled task.
            try Task.checkCancellation()
            throw error
        }
    }
}
