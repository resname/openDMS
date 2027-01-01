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
@Test(arguments: 1...8)
func readsRotatedPhoto(orientation: Int) async throws {
    let text = try sample("hausrat").text
    let pages = try await recognize(renderer.jpeg(text, quality: .photo, exifOrientation: orientation), "photo.jpg")
    #expect(pages.map(\.page) == [1] && pages.map(\.source) == [.ocr])
    #expect(wordRecall(of: pages, in: text) >= 0.85)
}

/// Several images in one file are pages only in TIFF.
private func image(_ type: UTType, _ texts: [String]) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, type.identifier as CFString, texts.count, nil))
    for text in texts {
        let jpeg = try renderer.jpeg(text, quality: .clean, exifOrientation: 1)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    }
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

@Test(arguments: [(UTType.heic, "a.heic"), (.png, "a.png"), (.tiff, "a.tiff"), (.jpeg, "a.jpg")])
func readsEveryImageFormat(type: UTType, name: String) async throws {
    let text = try sample("arzt").text
    let pages = try await recognize(image(type, [text]), name)
    #expect(pages.count == 1)
    #expect(wordRecall(of: pages, in: text) >= 0.9)
}

@Test func readsEveryPageOfATIFF() async throws {
    let texts = try [sample("arzt").text, sample("strom").text]
    let pages = try await recognize(image(.tiff, texts), "scan.tif")
    try #require(pages.map(\.page) == [1, 2])
    #expect(pages[0].text.contains("Schilddrüsenunterfunktion") && pages[1].text.contains("Jahresabrechnung"))
}

/// Without a white page behind it, black text on nothing is black on black.
@Test func readsAnImageWithoutBackground() async throws {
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

@Test(arguments: [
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
    }
    let average = recalls.reduce(0, +) / Double(recalls.count)
    #expect(recalls.count == 20)
    #expect(expected.contains(average), "average \(average), each \(recalls)")
}

/// Vision misses such lines on a perfectly white page.
@Test(arguments: [("personalausweis", "26.02.2026"), ("krankenkasse", "23.11.2026")])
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

@Test func usesAGoodTextLayer() async throws {
    // The image says something else, so the source of the text is certain.
    let layer = try sample("strom").text
    let pages = try await recognize(renderer.pdf([sample("arzt").text], quality: .clean, textLayer: layer), "a.pdf")
    #expect(pages.map(\.source) == [.embedded])
    #expect(wordRecall(of: pages, in: layer) >= 0.95)
}

@Test func ignoresGarbageTextLayer() async throws {
    let garbage = "\u{FFFD}\u{FFFD}#§ ~~ \u{FFFD}|| ··"
    let data = try renderer.pdf([sample("arzt").text], quality: .clean, textLayer: garbage)
    #expect(PDFDocument(data: data)?.page(at: 0)?.string?.contains("#§") == true)
    let pages = try await recognize(data, "garbage.pdf")
    try #require(pages.map(\.source) == [.ocr])
    #expect(pages[0].text.contains("Schilddrüsenunterfunktion"))
}

@Test func mixesTextPagesAndScannedPages() async throws {
    let text = try sample("strom").text
    let document = try #require(PDFDocument(data: renderer.pdf([text], quality: .clean, textLayer: text)))
    let scan = try #require(PDFDocument(data: renderer.pdf([sample("arzt").text], quality: .clean, textLayer: nil)))
    document.insert(try #require(scan.page(at: 0)), at: 1)
    let pages = try await recognize(#require(document.dataRepresentation()), "mixed.pdf")
    try #require(pages.map(\.page) == [1, 2] && pages.map(\.source) == [.embedded, .ocr])
    #expect(pages[0].text.contains("Jahresabrechnung") && pages[1].text.contains("Schilddrüsenunterfunktion"))
}

/// The page is stored on its side, and only its upper half is shown.
@Test func respectsRotationAndCropBox() async throws {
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

@Test func reportsAPasswordOnlyIfItIsNeeded() async throws {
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
@Test(arguments: [false, true])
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

@Test(arguments: ["a.jpg", "a.pdf", "a.heic"])
func reportsAFileThatIsSomethingElse(name: String) async throws {
    for content in ["This is a text, not a document.", ""] {
        await #expect(throws: TextRecognitionError.damaged) { try await recognize(Data(content.utf8), name) }
    }
}

// MARK: Files

@Test func passesOnErrorsOfTheFileSystem() async throws {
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

/// Vision notices it by itself, but pages with a text layer never get there.
@Test(arguments: [true, false])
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
        let start = Self.footprint()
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
                let growth = Self.footprint() - start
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

    /// The number that Activity Monitor shows as memory.
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_000_000 : .infinity
    }
}

/// Reads in a process of its own, because other tests use memory too. Vision frees its memory
/// late while other programs keep all processors busy, so this can fail on such a machine.
@Test func readsALongScanWithLittleMemory() async throws {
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
        #expect(result.growth < 500)
        #expect(result.longestDelay < .milliseconds(100))
    }
}
