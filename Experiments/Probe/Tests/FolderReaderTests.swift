import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Real files in a temporary folder.
struct FolderReaderTests {
    private let folder: URL

    init() throws {
        folder = URL.temporaryDirectory.appending(path: "probe-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func pdf() -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private func image(_ type: UTType) -> Data {
        let context = CGContext(
            data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        for i in 0..<300 { context.setFillColor(gray: Double(i * 37 % 255) / 255, alpha: 1); context.fill([CGRect(x: i, y: 0, width: 1, height: 300)]) }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private func write(_ data: Data, _ name: String) throws {
        try data.write(to: folder.appending(path: name))
    }

    private func read(_ name: String, change: (inout ReadRequest) -> Void = { _ in }) throws -> ReadOutcome {
        let entry = try #require(try FolderReader.list(folder).entries.first { $0.name == name })
        var request = ReadRequest(file: 1, name: name, kind: entry.kind, version: entry.version, purpose: .firstRead)
        change(&request)
        return FolderReader.read(request, in: folder)
    }

    @Test func listsOnlySupportedVisibleFiles() throws {
        for name in ["a.pdf", "b.JPG", "c.png", "d.heic", "e.tif", "f.txt", ".hidden.pdf", ".old.pdf.icloud"] {
            try write(Data("x".utf8), name)
        }
        try FileManager.default.createDirectory(at: folder.appending(path: "sub.pdf"), withIntermediateDirectories: false)
        let listing = try FolderReader.list(folder)
        #expect(listing.entries.map(\.name).sorted() == ["a.pdf", "b.JPG", "c.png", "d.heic", "e.tif"])
        #expect(Set(listing.entries.map(\.kind)) == [.pdf, .jpeg, .png, .heic, .tiff])
        #expect(listing.otherItems == 3)
        #expect(listing.entries.allSatisfy { !$0.isPlaceholder })
    }

    @Test func hashesEveryTypeThatOpens() throws {
        let files: [(String, Data)] = [
            ("a.pdf", pdf()), ("a.jpg", image(.jpeg)), ("a.png", image(.png)),
            ("a.heic", image(.heic)), ("a.tiff", image(.tiff)),
        ]
        for (name, data) in files {
            try write(data, name)
            let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(try read(name) == .checksum(expected), "\(name)")
        }
    }

    @Test func rejectsDamagedAndEmptyFiles() throws {
        try write(Data("not a document".utf8), "a.pdf")
        try write(Data("not an image".utf8), "a.png")
        try write(Data(), "b.pdf")
        for name in ["a.pdf", "a.png", "b.pdf"] { #expect(try read(name) == .doesNotOpen, "\(name)") }
    }

    @Test func rejectsHalfAPDF() throws {
        let data = pdf()
        try write(data.prefix(data.count / 2), "half.pdf")
        #expect(try read("half.pdf") == .doesNotOpen)
    }

    /// Why the repeated checksums matter: macOS opens half an image without complaint.
    @Test(arguments: [UTType.jpeg, .png, .heic])
    func halfAnImageStillOpens(_ type: UTType) throws {
        let data = image(type)
        let name = "half.\(type.preferredFilenameExtension!)"
        try write(data.prefix(data.count / 2), name)
        #expect(try read(name) != .doesNotOpen)
    }

    @Test func noticesThatTheFileChanged() throws {
        try write(pdf(), "a.pdf")
        #expect(try read("a.pdf") { $0.version.size += 1 } == .changedMeanwhile)
        #expect(try read("a.pdf") { $0.version.inode += 1; $0.purpose = .rehash } == .changedMeanwhile)
        #expect(try read("a.pdf") { $0.name = "gone.pdf" } == .changedMeanwhile)
    }

    @Test func automaticDownloadsCanBeSwitchedOff() {
        #expect(FolderReader.switchOffAutomaticDownloads() == nil)
    }
}
