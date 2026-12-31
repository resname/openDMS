import Foundation
import ImageIO
import OpenDMSCore
import OpenDMSSamples
import PDFKit
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import OpenDMSPlatform

private let renderer = SampleRenderer()

private func opens(_ data: Data, as kind: FileKind) async throws -> Bool {
    let file = URL.temporaryDirectory.appending(path: "DocumentProbeTests-\(UUID().uuidString)")
    try data.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let opens = await DocumentProbe().opens(file, as: kind)
    #expect(try Data(contentsOf: file) == data)
    return opens
}

private func image(_ type: UTType) throws -> Data {
    let jpeg = try renderer.jpeg("Rechnung", quality: .photo, exifOrientation: 6)
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil)), data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

@Test(arguments: [(UTType.jpeg, FileKind.jpeg), (.png, .png), (.heic, .heic), (.tiff, .tiff), (.heic, .jpeg)])
func opensImages(type: UTType, kind: FileKind) async throws {
    #expect(try await opens(image(type), as: kind))
}

@Test func opensPDFsAlsoWithAPassword() async throws {
    let pdf = try renderer.pdf(["Rechnung", "Seite 2"], quality: .clean, textLayer: nil)
    #expect(try await opens(pdf, as: .pdf))
    let locked = try #require(PDFDocument(data: pdf)?.dataRepresentation(options: [
        PDFDocumentWriteOption.userPasswordOption: "invented", PDFDocumentWriteOption.ownerPasswordOption: "invented",
    ]))
    try #require(PDFDocument(data: locked)?.isLocked == true)
    #expect(try await opens(locked, as: .pdf))
}

@Test(arguments: [0.1, 0.5, 0.9, 0.99])
func doesNotOpenAPDFThatWasCutOff(share: Double) async throws {
    let pdf = try renderer.pdf(["Rechnung", "Seite 2"], quality: .clean, textLayer: nil)
    #expect(try await !opens(pdf.prefix(Int(Double(pdf.count) * share)), as: .pdf))
}

@Test(arguments: [FileKind.pdf, .jpeg, .png, .heic, .tiff])
func doesNotOpenOtherContent(kind: FileKind) async throws {
    #expect(try await !opens(Data(), as: kind))
    #expect(try await !opens(Data("Not a document".utf8), as: kind))
    #expect(try await !opens(Data(count: 100_000), as: kind))
}

/// The scanner with the real file system and the real probe. Only the clock is moved.
@Test func theScannerSortsRealFiles() async throws {
    let inbox = URL.temporaryDirectory.appending(path: "DocumentProbeTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: inbox) }
    let pdf = try renderer.pdf(["Rechnung"], quality: .clean, textLayer: nil)
    try pdf.write(to: inbox.appending(path: "a.pdf"))
    try pdf.prefix(pdf.count / 2).write(to: inbox.appending(path: "half.pdf"))
    try Data("text".utf8).write(to: inbox.appending(path: "letter.docx"))

    let time = Mutex(Date.now)
    let scanner = InboxScanner(files: CoordinatedFileStore(), probe: DocumentProbe(), clock: { time.withLock { $0 } })
    func names(_ entries: [FileEntry]) -> [String] { entries.map { $0.url.lastPathComponent } }
    #expect(names(try await scanner.scan(inbox).unsettled) == ["a.pdf", "half.pdf"])
    time.withLock { $0 += 5 }
    let second = try await scanner.scan(inbox)
    #expect(names(second.ready) == ["a.pdf"] && names(second.unsettled) == ["half.pdf"])
    time.withLock { $0 += 120 }
    let third = try await scanner.scan(inbox)
    #expect(names(third.ready) == ["a.pdf"] && names(third.damaged) == ["half.pdf"])
    #expect(names(third.unsupported) == ["letter.docx"] && third.unreadable.isEmpty && third.nextCheck == nil)
}

/// Waits for the check of image ends, which comes with the changes to text recognition. Once
/// `DocumentProbe.isComplete` uses it, this fails: then remove `withKnownIssue`.
@Test(arguments: [UTType.jpeg, .png, .heic])
func doesNotOpenAnImageThatWasCutOff(type: UTType) async throws {
    let data = try image(type)
    let opened = try await opens(data.prefix(data.count * 3 / 4), as: .jpeg)
    withKnownIssue { #expect(!opened) }
}

@Test func doesNotOpenWhatIsNotAFile() async {
    let probe = DocumentProbe()
    #expect(await !probe.opens(.temporaryDirectory, as: .pdf))
    #expect(await !probe.opens(.temporaryDirectory.appending(path: "missing-\(UUID()).pdf"), as: .pdf))
}
