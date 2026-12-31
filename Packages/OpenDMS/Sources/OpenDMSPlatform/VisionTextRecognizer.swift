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
    /// In pixels. Limits large photos and pages of unusual size, such as posters.
    private static let maximumSide = 4000.0
    /// A text layer with fewer letters and digits can be the stamp of a scan app or a fax.
    private static let lettersOfAStamp = 300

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

        var pages: [PageText] = [], brake = MemoryBrake()
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let content = try autoreleasepool { try Self.content(ofPage: index, in: document) }
            var text = content.text, source = PageText.Source.embedded
            if let image = content.image {
                let read = try await self.text(in: image, .up, &brake)
                if text.isEmpty || TextLayerJudge.isUsable(read) && read.letters > text.letters {
                    (text, source) = (read, .ocr)
                }
            }
            pages.append(PageText(page: index + 1, text: text, source: source))
        }
        return pages
    }

    /// The usable text layer of a page, or else nothing, and an image if Vision has to read it.
    private static func content(
        ofPage index: Int, in document: PDFDocument
    ) throws -> (text: String, image: CVPixelBuffer?) {
        guard let page = document.page(at: index) else { throw TextRecognitionError.damaged }
        let layer = page.string ?? ""
        guard TextLayerJudge.isUsable(layer) else { return ("", try image(of: page)) }
        // Looking for images takes time, so only if the text is short.
        let isStampOnScan = layer.letters < lettersOfAStamp && page.pageRef.map(PageImages.share) ?? 0 > 0.5
        return (layer, isStampOnScan ? try image(of: page) : nil)
    }

    private static func image(of page: PDFPage) throws -> CVPixelBuffer {
        // Without the rotation of the page, which PDFKit applies when it draws.
        var size = page.bounds(for: .cropBox).size
        if !page.rotation.isMultiple(of: 180) { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite
        else { throw TextRecognitionError.damaged }
        let scale = min(dotsPerInch / 72, maximumSide / max(size.width, size.height))
        return try drawn(width: Int(size.width * scale), height: Int(size.height * scale)) {
            $0.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: $0)
        }
    }

    // MARK: Images

    private func pagesOfImage(_ data: Data) async throws -> [PageText] {
        guard !ImageEnd.isMissing(in: data),
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { throw TextRecognitionError.damaged }
        // Only TIFF has pages. In other formats, further images are versions of the same photo.
        let isTIFF = CGImageSourceGetType(source) as String? == UTType.tiff.identifier
        let indices = isTIFF ? Array(0..<CGImageSourceGetCount(source)) : [CGImageSourceGetPrimaryImageIndex(source)]

        var pages: [PageText] = [], brake = MemoryBrake()
        for index in indices {
            try Task.checkCancellation()
            let (image, orientation) = try autoreleasepool { try Self.image(index, in: source) }
            let text = try await text(in: image, orientation, &brake)
            pages.append(PageText(page: pages.count + 1, text: text, source: .ocr))
        }
        return pages
    }

    static func image(
        _ index: Int, in source: CGImageSource
    ) throws -> (CVPixelBuffer, CGImagePropertyOrientation) {
        // Decodes directly to this size and never enlarges. Without the cache, the source would
        // keep every page.
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maximumSide,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options)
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
    static func drawn(width: Int, height: Int, _ draw: (CGContext) -> Void) throws -> CVPixelBuffer {
        let width = max(width, 1), height = max(height, 1)
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        guard let buffer = created else { throw TextRecognitionError.failed }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw TextRecognitionError.failed }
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
    private func text(
        in image: CVPixelBuffer, _ orientation: CGImagePropertyOrientation, _ brake: inout MemoryBrake
    ) async throws -> String {
        try await brake.beforeNextPage()
        do {
            return try await request.perform(on: image, orientation: orientation).map(\.transcript).joined(separator: "\n")
        } catch {
            throw Self.failure(error)
        }
    }

    /// Hides the description of an error of Vision, which could contain anything.
    static func failure(_ error: any Error) -> any Error {
        // Vision has an error of its own for a cancelled task.
        Task.isCancelled ? CancellationError() : TextRecognitionError.failed
    }
}

private extension String {
    /// How many letters and digits there are.
    var letters: Int { count { $0.isLetter || $0.isNumber } }
}
