import CoreGraphics
import Foundation
import ImageIO
import OpenDMSCore
import OpenDMSSamples
import PDFKit
import Synchronization
import Testing
import UniformTypeIdentifiers
import Vision
@testable import OpenDMSPlatform

private let renderer = SampleRenderer()
private let recognizer = VisionTextRecognizer()

private func sample(_ id: String) throws -> SampleDocument { try #require(SampleDocuments.all.first { $0.id == id }) }

/// A folder that disappears with the test. Keep it alive until the file has been read.
private final class Folder {
    let url = URL.temporaryDirectory.appending(
        path: "VisionTextRecognizerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ data: Data, _ name: String) throws -> URL {
        let file = url.appending(path: name)
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }
}

private func recognize(_ data: Data, _ name: String) async throws -> [PageText] {
    let folder = try Folder()
    defer { withExtendedLifetime(folder) {} }
    return try await recognizer.recognize(folder.write(data, name))
}

/// The share of the words that were found, each as often as it occurs. Upper and lower case
/// and punctuation around a word do not count.
private func wordRecall(of pages: [PageText], in text: String) -> Double {
    func words(_ text: String) -> [String: Int] {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .alphanumerics.inverted) }
        return Dictionary(words.filter { !$0.isEmpty }.map { ($0, 1) }, uniquingKeysWith: +)
    }
    let expected = words(text), found = words(pages.map(\.text).joined(separator: "\n"))
    let hits = expected.reduce(0) { $0 + min($1.value, found[$1.key] ?? 0) }
    return Double(hits) / Double(expected.values.reduce(0, +))
}

// MARK: Images

@Test func systemReadsGermanAndEnglish() {
    let supported = RecognizeTextRequest().supportedRecognitionLanguages.map(\.minimalIdentifier)
    let wanted = ["de-DE", "en-US"].map { Locale.Language(identifier: $0).minimalIdentifier }
    #expect(Set(supported).isSuperset(of: wanted))
}

/// Photos of an iPhone usually have orientation 6.
@Test(.usesVision, arguments: 1...8)
func readsRotatedPhoto(orientation: Int) async throws {
    let text = try sample("hausrat").text
    let pages = try await recognize(renderer.jpeg(text, quality: .photo, exifOrientation: orientation), "photo.jpg")
    #expect(pages.map(\.page) == [1] && pages.map(\.source) == [.ocr])
    #expect(wordRecall(of: pages, in: text) >= 0.85)
}

/// Several images in one file are pages only in TIFF.
private func image(_ type: UTType, _ texts: [String], exifOrientation: Int = 1) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, type.identifier as CFString, texts.count, nil))
    for text in texts {
        let jpeg = try renderer.jpeg(text, quality: .clean, exifOrientation: exifOrientation)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    }
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

@Test(.usesVision, arguments: [(UTType.heic, "a.heic"), (.png, "a.png"), (.tiff, "a.tiff"), (.jpeg, "a.jpg")])
func readsEveryImageFormat(type: UTType, name: String) async throws {
    let text = try sample("arzt").text
    let pages = try await recognize(image(type, [text]), name)
    #expect(pages.count == 1)
    #expect(wordRecall(of: pages, in: text) >= 0.9)
}

/// The usual format of an iPhone.
@Test(.usesVision, arguments: [3, 6, 8])
func readsRotatedHEIC(orientation: Int) async throws {
    let text = try sample("arzt").text
    let data = try image(.heic, [text], exifOrientation: orientation)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    #expect(properties?[kCGImagePropertyOrientation] as? Int == orientation)
    #expect(try await wordRecall(of: recognize(data, "a.heic"), in: text) >= 0.9)
}

/// 16 megapixels, and 8,000 pixels for the long side. Smaller ones are never enlarged.
@Test(arguments: [
    (CGSize(width: 2480, height: 3508), 1), (CGSize(width: 4000, height: 4000), 1),
    (CGSize(width: 8000, height: 2000), 1), (CGSize(width: 8000, height: 8000), 0.5),
    (CGSize(width: 1000, height: 16000), 0.5), (CGSize(width: 4000, height: 16000), 0.5), (.zero, 1),
])
func limitsAreaAndLength(size: CGSize, scale: Double) {
    #expect(VisionTextRecognizer.scale(toLimit: size) == scale)
}

@Test(.usesVision, arguments: [
    (UTType.jpeg, 6000, 4757), (.heic, 6000, 4757), (.png, 4900, 4757), (.tiff, 4758, 4757), (.jpeg, 4700, 4700),
])
func limitsTheSizeOfImages(type: UTType, height: Int, limit: Int) async throws {
    let text = try sample("arzt").text
    let small = try #require(CGImageSourceCreateWithData(
        renderer.jpeg(text, quality: .photo, exifOrientation: 1) as CFData, nil))
    let page = try #require(CGImageSourceCreateImageAtIndex(small, 0, nil))
    let width = height * 2480 / 3508
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.draw(page, in: CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))

    let source = try #require(CGImageSourceCreateWithData(data, nil))
    let buffer = try VisionTextRecognizer.image(0, in: source)
    #expect(abs(CVPixelBufferGetHeight(buffer) - limit) <= 1)
    #expect(abs(CVPixelBufferGetWidth(buffer) - limit * 2480 / 3508) <= 2)
    #expect(CVPixelBufferGetHeight(buffer) * CVPixelBufferGetWidth(buffer) <= 16_010_000)
    #expect(try await wordRecall(of: recognize(data as Data, "a.jpg"), in: text) >= 0.95)
}

@Test(.usesVision) func readsEveryPageOfATIFF() async throws {
    let texts = try [sample("arzt").text, sample("strom").text]
    let pages = try await recognize(image(.tiff, texts), "scan.tif")
    try #require(pages.map(\.page) == [1, 2])
    #expect(pages[0].text.contains("Schilddrüsenunterfunktion") && pages[1].text.contains("Jahresabrechnung"))
}

/// Decides how long the recognition may take, and needs no Vision.
@Test func countsPages() async throws {
    let texts = try [sample("arzt").text, sample("strom").text]
    func count(_ data: Data) async throws -> Int? { try await VisionTextRecognizer { _ in data }.pageCount(of: URL(filePath: "/a")) }
    #expect(try await count(renderer.pdf(texts, quality: .clean, textLayer: nil)) == 2)
    #expect(try await count(image(.tiff, texts)) == 2)
    #expect(try await count(image(.png, [texts[0]])) == 1)
    #expect(try await count(Data("%PDF-".utf8)) == nil)
}

/// Without a white page behind it, black text on nothing is black on black.
@Test(.usesVision) func readsAnImageWithoutBackground() async throws {
    let context = try #require(CGContext(
        data: nil, width: 1200, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let font = CTFontCreateWithName("Helvetica" as CFString, 100, nil)
    let text = NSAttributedString(string: "Rechnung", attributes: [.init(kCTFontAttributeName as String): font])
    context.textPosition = CGPoint(x: 100, y: 100)
    CTLineDraw(CTLineCreateWithAttributedString(text), context)
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))
    #expect(try await recognize(data as Data, "a.png").map(\.text) == ["Rechnung"])
}

@Test(.usesVision, arguments: [
    (SampleRenderer.Quality.clean, 0.95...1), (.photo, 0.85...1),
    // Most of it is right, but some letters and digits are not.
    (.worn, 0.85...0.95),
    // Belongs in review. If this becomes readable, it no longer tests what it should.
    (.poor, 0...0.3),
])
func readsTheSamples(quality: SampleRenderer.Quality, expected: ClosedRange<Double>) async throws {
    var recalls: [Double] = []
    for sample in SampleDocuments.all {
        let pages = try await recognize(renderer.jpeg(sample.text, quality: quality, exifOrientation: 1), "photo.jpg")
        recalls.append(wordRecall(of: pages, in: sample.text))
        // An unreadable page must not look like an empty one.
        #expect(pages.map(\.isComplete) == [quality != .poor], "\(sample.id)")
    }
    let average = recalls.reduce(0, +) / Double(recalls.count)
    #expect(recalls.count == 20)
    #expect(expected.contains(average), "average \(average), each \(recalls)")
}

/// Vision misses such lines on a perfectly white page.
@Test(.usesVision, arguments: [("personalausweis", "26.02.2026"), ("krankenkasse", "23.11.2026")])
func findsADateThatStandsAlone(id: String, date: String) async throws {
    let text = try "Seite 13\n" + sample(id).text
    let pages = try await recognize(renderer.jpeg(text, quality: .clean, exifOrientation: 1), "scan.jpg")
    #expect(try #require(pages.first).text.split(separator: "\n").contains(Substring(date)))
}

// MARK: PDF

private func pdf(
    pages: Int, _ paper: CGRect, isLinearized: Bool = false, draw: (CGContext, _ page: Int) -> Void
) throws -> Data {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    var paper = paper
    let context = try #require(CGContext(
        consumer: consumer, mediaBox: &paper, [kCGPDFContextCreateLinearizedPDF: isLinearized] as CFDictionary))
    for page in 1...pages {
        context.beginPDFPage(nil)
        draw(context, page)
        context.endPDFPage()
    }
    context.closePDF()
    return data as Data
}

@Test(.usesVision) func usesAGoodTextLayer() async throws {
    // The image says something else and more, so the source of the text is certain, and so is
    // that nobody compared the two.
    let layer = try sample("hausrat").text, image = try sample("arzt").text + "\n" + sample("strom").text
    let pages = try await recognize(renderer.pdf([image], quality: .clean, textLayer: layer), "a.pdf")
    #expect(pages.map(\.source) == [.embedded])
    #expect(wordRecall(of: pages, in: layer) >= 0.95)
}

@Test(.usesVision) func ignoresGarbageTextLayer() async throws {
    let garbage = "\u{FFFD}\u{FFFD}#§ ~~ \u{FFFD}|| ··"
    let data = try renderer.pdf([sample("arzt").text], quality: .clean, textLayer: garbage)
    #expect(PDFDocument(data: data)?.page(at: 0)?.string?.contains("#§") == true)
    let pages = try await recognize(data, "garbage.pdf")
    try #require(pages.map(\.source) == [.ocr])
    #expect(pages[0].text.contains("Schilddrüsenunterfunktion"))
}

private let stamp = "Gescannt mit der Beispiel-App, jetzt kostenlos im Store laden"

/// Scan apps put such a line on every page. It is good text, but not that of the document.
@Test(.usesVision) func readsAScanBehindAStamp() async throws {
    #expect(TextLayerJudge.isUsable(stamp))
    let text = try sample("arzt").text
    let pages = try await recognize(renderer.pdf([text], quality: .photo, textLayer: stamp), "a.pdf")
    #expect(pages.map(\.source) == [.ocr])
    #expect(wordRecall(of: pages, in: text) >= 0.85)
    #expect(pages.first?.text.hasPrefix(stamp) == true)
}

/// The letterhead is an image behind the text. Its text is new, and that of the page is exact.
@Test(.usesVision) func keepsTheExactTextOnALetterhead() async throws {
    let head = "Musterbank eG, Beispielplatz 5, 12345 Beispielstadt, Telefon 0123 456789"
    let letter = "Ihre neue IBAN lautet DE00 1234 5678 9012 3456 78.\nKunden-Nr. 0O1l-8B5S/77"
    let scan = try #require(PDFDocument(data: renderer.pdf([head], quality: .clean, textLayer: nil))?.page(at: 0)?.pageRef)
    let data = try pdf(pages: 1, CGRect(x: 0, y: 0, width: 595, height: 842)) { context, _ in
        context.drawPDFPage(scan)
        for (index, line) in letter.split(separator: "\n").enumerated() {
            let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
            context.textPosition = CGPoint(x: 70, y: 500 - 20 * index)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
                string: String(line), attributes: [.init(kCTFontAttributeName as String): font])), context)
        }
    }
    let pages = try await recognize(data, "a.pdf")
    #expect(pages.map(\.source) == [.ocr])
    let text = try #require(pages.first).text
    #expect(text.hasPrefix(letter) && text.dropFirst(letter.count).contains("Beispielplatz 5"))
}

/// A small scan with a text layer of its own. OCR would only repeat it.
@Test(.usesVision) func addsNothingIfTheScanSaysTheSame() async throws {
    let text = try String(sample("strom").text.prefix(200))
    let pages = try await recognize(renderer.pdf([text], quality: .clean, textLayer: text), "a.pdf")
    #expect(pages.map(\.source) == [.embedded])
    #expect(wordRecall(of: pages, in: text) == 1)
}

@Test(.usesVision) func keepsAShortTextLayerIfTheScanGivesLess() async throws {
    let pages = try await recognize(renderer.pdf([sample("arzt").text], quality: .poor, textLayer: stamp), "a.pdf")
    #expect(pages.map(\.source) == [.embedded] && pages.map(\.isComplete) == [false])
    #expect(pages.first?.text.contains("Beispiel-App") == true)
}

@Test(.usesVision) func mixesTextPagesAndScannedPages() async throws {
    let text = try sample("hausrat").text
    let document = try #require(PDFDocument(data: renderer.pdf([text], quality: .clean, textLayer: text)))
    let scan = try #require(PDFDocument(data: renderer.pdf([sample("arzt").text], quality: .clean, textLayer: nil)))
    document.insert(try #require(scan.page(at: 0)), at: 1)
    let pages = try await recognize(#require(document.dataRepresentation()), "mixed.pdf")
    try #require(pages.map(\.page) == [1, 2] && pages.map(\.source) == [.embedded, .ocr])
    #expect(pages[0].text.contains("Beitragsrechnung") && pages[1].text.contains("Schilddrüsenunterfunktion"))
}

/// The page is stored on its side, and only its upper half is shown.
@Test(.usesVision) func respectsRotationAndCropBox() async throws {
    let text = try sample("hausrat").text
    let jpeg = try renderer.jpeg(text, quality: .clean, exifOrientation: 6)
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let sideways = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(sideways.width == 3508 && sideways.height == 2480)
    let paper = CGRect(x: 0, y: 0, width: 842, height: 595)
    let data = try pdf(pages: 1, paper) { context, _ in context.draw(sideways, in: paper) }
    let document = try #require(PDFDocument(data: data)), page = try #require(document.page(at: 0))
    page.rotation = 90
    for (half, isReadable) in [(CGRect(x: 0, y: 0, width: 421, height: 595), true), (CGRect(x: 421, y: 0, width: 421, height: 595), false)] {
        page.setBounds(half, for: .cropBox)
        let pages = try await recognize(#require(document.dataRepresentation()), "a.pdf")
        try #require(pages.count == 1)
        #expect((wordRecall(of: pages, in: text) >= 0.9) == isReadable)
        #expect(pages[0].text.isEmpty != isReadable)
    }
}

@Test(.usesVision) func reportsAPasswordOnlyIfItIsNeeded() async throws {
    let text = try sample("strom").text
    let document = try #require(PDFDocument(data: renderer.pdf([text], quality: .clean, textLayer: text)))
    let locked = try #require(document.dataRepresentation(options: [
        PDFDocumentWriteOption.userPasswordOption: "test", PDFDocumentWriteOption.ownerPasswordOption: "test",
    ]))
    await #expect(throws: TextRecognitionError.passwordProtected) { try await recognize(locked, "a.pdf") }
    // This one can be opened by everybody and restricts only what they may do.
    let restricted = try #require(document.dataRepresentation(options: [
        PDFDocumentWriteOption.ownerPasswordOption: "test",
    ]))
    #expect(try await wordRecall(of: recognize(restricted, "a.pdf"), in: text) >= 0.9)
}

/// A linearized PDF has its table of contents at the start and opens although its end is
/// missing.
@Test(.usesVision, arguments: [false, true])
func reportsATruncatedPDF(isLinearized: Bool) async throws {
    let whole = try pdf(pages: 20, CGRect(x: 0, y: 0, width: 595, height: 842), isLinearized: isLinearized) {
        $0.fill([CGRect(x: 0, y: 0, width: $1, height: $1)])
    }
    #expect(String(decoding: whole.prefix(1024), as: UTF8.self).contains("Linearized") == isLinearized)
    for length in [10, whole.count / 2, whole.count * 9 / 10, whole.count - 10] {
        await #expect(throws: TextRecognitionError.damaged) { try await recognize(whole.prefix(length), "a.pdf") }
    }
    #expect(PDFDocument(data: whole.prefix(whole.count - 10)) != nil || !isLinearized)
}

@Test(.usesVision, arguments: ["a.jpg", "a.pdf", "a.heic"])
func reportsAFileThatIsSomethingElse(name: String) async throws {
    for content in ["This is a text, not a document.", ""] {
        await #expect(throws: TextRecognitionError.damaged) { try await recognize(Data(content.utf8), name) }
    }
}

// MARK: Files

@Test(.usesVision) func passesOnErrorsOfTheFileSystem() async throws {
    let folder = try Folder()
    let file = try folder.write(Data("content".utf8), "a.pdf")
    await #expect(throws: FileStoreError.notFound) { try await recognizer.recognize(folder.url.appending(path: "b.pdf")) }
    await #expect(throws: FileStoreError.other(EFTYPE)) { try await recognizer.recognize(folder.url) }
    #expect(chmod(file.path(), 0) == 0)
    await #expect(throws: FileStoreError.accessLost) { try await recognizer.recognize(file) }
}

/// Real placeholders exist only in iCloud Drive and cannot be made in a test.
@Test func reportsAPlaceholder() async throws {
    let recognizer = VisionTextRecognizer { _ in throw FileStoreError.notLocal }
    await #expect(throws: TextRecognitionError.notLocal) { try await recognizer.recognize(URL(filePath: "/a.pdf")) }
}

/// `FileStoreError` would mean that the file cannot be reached, and a caller would wait for it.
@Test func reportsAFailureOfTheSystemAsItsOwnCase() {
    #expect(throws: TextRecognitionError.failed) {
        try VisionTextRecognizer.drawn(width: 1 << 40, height: 1 << 40) { _ in }
    }
    #expect(VisionTextRecognizer.failure(VisionError.internalError("text of the page")) as? TextRecognitionError == .failed)
}

/// Vision notices it by itself, but pages with a text layer never get there.
@Test(.usesVision, arguments: [true, false])
func stopsBetweenPagesWhenCancelled(hasTextLayer: Bool) async throws {
    let text = try sample("strom").text
    let data = try renderer.pdf([text, text], quality: .clean, textLayer: hasTextLayer ? text : nil)
    let recognizer = VisionTextRecognizer { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return data
    }
    await #expect(throws: CancellationError.self) {
        try await Task { try await recognizer.recognize(URL(filePath: "/a.pdf")) }.value
    }
}

// MARK: Long documents

/// Watches memory and the main thread from a thread of its own, so that busy Swift tasks
/// cannot disturb the measurement.
private final class Monitor: Sendable {
    struct Result {
        var samples = 0
        /// In MB, compared to the start.
        var growth = 0.0
        var longestDelay = Duration.zero
        var isRunning = true
    }
    private let result = Mutex(Result())
    private let stopped = DispatchSemaphore(value: 0)

    init() {
        let start = MemoryBrake.footprint()
        Thread.detachNewThread { [self] in
            while result.withLock({ $0.isRunning }) {
                let answered = DispatchSemaphore(value: 0)
                let asked = ContinuousClock.now
                DispatchQueue.main.async { [self] in
                    let delay = ContinuousClock.now - asked
                    result.withLock { $0.longestDelay = max($0.longestDelay, delay) }
                    answered.signal()
                }
                answered.wait()
                let growth = MemoryBrake.footprint() - start
                result.withLock {
                    $0.growth = max($0.growth, growth)
                    $0.samples += 1
                }
                usleep(5000)
            }
            stopped.signal()
        }
    }

    func stop() -> Result {
        result.withLock { $0.isRunning = false }
        stopped.wait()
        return result.withLock { $0 }
    }
}

/// Reads in a process of its own, because other tests use memory too.
@Test(.usesVision) func keepsNoPageOfALongScanInMemory() async throws {
    let folder = try Folder()
    defer { withExtendedLifetime(folder) {} }
    let texts = SampleDocuments.all.filter { $0.id != "unleserlich" }.map(\.text)
    let scans = (1...80).map { "\(texts[$0 % texts.count])\nDies ist die Seite \($0) von achtzig Seiten." }
    let file = try folder.write(renderer.pdf(scans, quality: .clean, textLayer: nil), "long.pdf")

    await #expect(processExitsWith: .success) { [file = file as URL] in
        let monitor = Monitor()
        let pages = try await VisionTextRecognizer().recognize(file)
        let result = monitor.stop()

        #expect(pages.map(\.page) == Array(1...80))
        for page in pages {
            #expect(page.source == .ocr && page.text.contains("Dies ist die Seite \(page.page) von achtzig Seiten."))
        }
        #expect(result.samples > 100)
        // A page that stays in memory takes 35 MB. Less than half of that also holds while
        // other programs keep all processors busy and the system takes memory back late.
        #expect(result.growth / 80 < 15, "grew by \(result.growth) MB")
        #expect(result.longestDelay < .milliseconds(100))
    }
}
