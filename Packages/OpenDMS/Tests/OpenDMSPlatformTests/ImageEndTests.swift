import CoreGraphics
import Foundation
import ImageIO
import OpenDMSCore
import OpenDMSSamples
import Testing
import UniformTypeIdentifiers
@testable import OpenDMSPlatform

private func image(_ type: UTType, _ properties: [CFString: Any] = [:]) throws -> Data {
    let jpeg = try SampleRenderer().jpeg("Rechnung", quality: .photo, exifOrientation: 1)
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

private func box(_ type: String, _ content: Data, size: UInt32? = nil) -> Data {
    withUnsafeBytes(of: (size ?? UInt32(content.count + 8)).bigEndian) { Data($0) } + Data(type.utf8) + content
}

@Test(arguments: [UTType.jpeg, .png, .heic])
func findsTheMissingEnd(type: UTType) async throws {
    let whole = try image(type)
    #expect(!ImageEnd.isMissing(in: whole))
    for percent in [10, 50, 95] {
        let cut = whole.prefix(whole.count * percent / 100)
        #expect(ImageEnd.isMissing(in: cut), "\(percent) %")
        // A slice with other indices.
        #expect(ImageEnd.isMissing(in: (Data([1, 2, 3]) + cut).dropFirst(3)), "\(percent) %")
        let failing = VisionTextRecognizer { _ in Data(cut) }
        await #expect(throws: TextRecognitionError.damaged) { try await failing.recognize(URL(filePath: "/a")) }
    }
}

/// Phones put a film behind the photo, and some programs leave other data there.
@Test(arguments: [UTType.jpeg, .png, .heic])
func acceptsDataBehindTheImage(type: UTType) throws {
    let whole = try image(type)
    let film = box("ftyp", Data("mp42".utf8)) + box("moov", Data(count: 50)) + box("mdat", Data(repeating: 0xFF, count: 5000))
    for extra in [Data([0]), Data(count: 100), Data("SEFT, MotionPhoto_Data".utf8), Data(repeating: 0xFF, count: 5000), film] {
        #expect(!ImageEnd.isMissing(in: whole + extra), "\(extra.count) bytes")
    }
    // The film is cut, not the photo.
    #expect(!ImageEnd.isMissing(in: whole + box("mpvd", film).dropLast(1000)))
}

/// The small image in the camera data has an end of its own.
@Test func ignoresTheEndOfTheThumbnail() throws {
    let photo = try image(.jpeg), thumbnail = Data([0xFF, 0xD8, 0xFF, 0xD9])
    let cameraData = Data([0xFF, 0xE1, 0, UInt8(thumbnail.count + 2)]) + thumbnail
    let whole = photo.prefix(2) + cameraData + photo.dropFirst(2)
    #expect(!ImageEnd.isMissing(in: whole))
    #expect(ImageEnd.isMissing(in: whole.dropLast(2)))
    #expect(ImageEnd.isMissing(in: whole.prefix(whole.count / 2)))
}

/// These have several scans, with tables between them.
@Test func acceptsAProgressiveJPEG() throws {
    let whole = try image(.jpeg, [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]])
    try #require(whole.ranges(of: Data([0xFF, 0xDA])).count > 1)
    #expect(!ImageEnd.isMissing(in: whole))
    #expect(ImageEnd.isMissing(in: whole.dropLast(2)))
}

@Test func acceptsABoxThatReachesToTheEnd() throws {
    let start = box("ftyp", Data("heic".utf8)) + box("meta", Data(count: 20))
    #expect(!ImageEnd.isMissing(in: start + box("mdat", Data(count: 30), size: 0)))
    #expect(!ImageEnd.isMissing(in: start + box("mdat", Data([0, 0, 0, 0, 0, 0, 0, 46]) + Data(count: 30), size: 1)))
    #expect(ImageEnd.isMissing(in: start + box("mdat", Data([0, 0, 0, 0, 0, 0, 0, 47]) + Data(count: 30), size: 1)))
}

@Test func saysNothingAboutOtherData() {
    for data in [Data(), Data("text".utf8), Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0])] {
        #expect(!ImageEnd.isMissing(in: data))
    }
}

/// Other formats use the same boxes, but describe their content in a different place.
@Test func acceptsBoxesWithoutADescription() {
    let raw = box("ftyp", Data("crx ".utf8)) + box("moov", Data(count: 20)) + box("mdat", Data(count: 30))
    #expect(!ImageEnd.isMissing(in: raw))
    #expect(ImageEnd.isMissing(in: raw.dropLast()))
}
