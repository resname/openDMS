import Foundation
import ImageIO
import OpenDMSSamples
import PDFKit
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import OpenDMSCore
@testable import OpenDMSPlatform

private let renderer = SampleRenderer()

private func opens(_ data: Data, as kind: FileKind) async throws -> Bool {
    let file = URL.temporaryDirectory.appending(path: "DocumentProbeTests-\(UUID().uuidString)")
    try data.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let opens = try await DocumentProbe().opens(file, as: kind)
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

@Test(arguments: [(UTType.jpeg, FileKind.jpeg), (.png, .png), (.heic, .heic), (.tiff, .tiff)])
func opensImages(type: UTType, kind: FileKind) async throws {
    #expect(try await opens(image(type), as: kind))
}

/// The content decides, not the name, as it does when the text is read.
@Test func opensFilesWithAWrongName() async throws {
    #expect(try await opens(image(.heic), as: .jpeg))
    #expect(try await opens(image(.jpeg), as: .pdf))
    #expect(try await opens(renderer.pdf(["Rechnung"], quality: .clean, textLayer: nil), as: .jpeg))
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
    try #require(try await opens(pdf, as: .pdf))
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
    let scanner = InboxScanner(files: CoordinatedFileStore(), probe: DocumentProbe(), clock: { time.withLock { $0 } },
        uptime: { time.withLock { $0.timeIntervalSinceReferenceDate } }, patience: .seconds(60))
    func names(_ entries: [FileEntry]) -> [String] { entries.map { $0.url.lastPathComponent } }
    #expect(names(try await scanner.scan(inbox).unsettled) == ["a.pdf", "half.pdf"])
    time.withLock { $0 += 5 }
    let second = try await scanner.scan(inbox)
    #expect(names(second.ready) == ["a.pdf"] && names(second.unsettled) == ["half.pdf"])
    time.withLock { $0 += 120 }
    let third = try await scanner.scan(inbox)
    #expect(names(third.ready) == ["a.pdf"] && names(third.damaged) == ["half.pdf"])
    #expect(names(third.unsupported) == ["letter.docx"] && third.unreadable.isEmpty)
}

@Test(arguments: [UTType.jpeg, .png, .heic])
func doesNotOpenAnImageThatWasCutOff(type: UTType) async throws {
    let data = try image(type)
    let opened = try await opens(data.prefix(data.count * 3 / 4), as: .jpeg)
    #expect(!opened)
}

@Test func doesNotOpenWhatIsNotAFile() async throws {
    let probe = DocumentProbe()
    #expect(try await !probe.opens(.temporaryDirectory, as: .pdf))
    #expect(try await !probe.opens(.temporaryDirectory.appending(path: "missing-\(UUID()).pdf"), as: .pdf))
}

/// The caller notes it before PDFKit or ImageIO gets the content.
@Test func saysWhenItBeginsToParse() async throws {
    struct Full: Error {}
    let file = URL.temporaryDirectory.appending(path: "DocumentProbeTests-\(UUID()).pdf")
    try renderer.pdf(["Rechnung"], quality: .clean, textLayer: nil).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    await #expect(throws: Full.self) { try await DocumentProbe().opens(file, as: .pdf) { throw Full() } }
}

/// A real app holds one of two files, and it is not the fault of the file.
@Test func aFileHeldByAnotherAppHoldsUpNoOther() async throws {
    let inbox = URL.temporaryDirectory.appending(path: "DocumentProbeTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: inbox) }
    let pdf = try renderer.pdf(["Rechnung"], quality: .clean, textLayer: nil), held = inbox.appending(path: "held.pdf")
    for file in [held, inbox.appending(path: "z.pdf")] { try pdf.write(to: file) }
    let app = WritingApp()
    await app.hold(held)

    let probe = DocumentProbe(access: CoordinatedAccess(waitLimit: 1)), time = Mutex(Date.now)
    // It was not parsed, so it has not failed to open either.
    await #expect(throws: FileStoreError.notLocal) { try await probe.opens(held, as: .pdf) { Issue.record() } }
    let scanner = InboxScanner(
        files: CoordinatedFileStore(), probe: probe, clock: { time.withLock { $0 } },
        uptime: { time.withLock { $0.timeIntervalSinceReferenceDate } }, patience: .seconds(60))
    func names(_ entries: [FileEntry]) -> [String] { entries.map { $0.url.lastPathComponent } }
    _ = try await scanner.scan(inbox)
    for _ in 0..<2 {
        time.withLock { $0 += 125 }
        let result = try await scanner.scan(inbox)
        #expect(names(result.ready) == ["z.pdf"] && names(result.unsettled) == ["held.pdf"] && result.damaged.isEmpty)
    }
    app.release()
    #expect(app.wasReleasedInTime)
    let result = try await scanner.scan(inbox)
    #expect(names(result.ready) == ["held.pdf", "z.pdf"])
}
