import CoreGraphics
import Foundation
import ImageIO
import OpenDMSSamples
import Testing

private let renderer = SampleRenderer()

@Test(arguments: [SampleRenderer.Quality.clean, .photo, .worn, .poor])
func alwaysDrawsTheSame(quality: SampleRenderer.Quality) throws {
    let first = try renderer.jpeg("Rechnung", quality: quality, exifOrientation: 1)
    #expect(try renderer.jpeg("Rechnung", quality: quality, exifOrientation: 1) == first)
    #expect(try renderer.jpeg("Mahnung", quality: quality, exifOrientation: 1) != first)
}

/// Also after a second, so the file contains no time.
@Test func alwaysWritesTheSamePDF() async throws {
    let first = try renderer.pdf(["Eins", "Zwei"], quality: .clean, textLayer: "Drei")
    try await Task.sleep(for: .milliseconds(1100))
    #expect(try renderer.pdf(["Eins", "Zwei"], quality: .clean, textLayer: "Drei") == first)
    let document = try CGPDFDocument(#require(CGDataProvider(data: first as CFData)))
    #expect(document?.numberOfPages == 2)
}

/// Like a camera: the pixels are turned, and the file says how.
@Test(arguments: 1...8)
func storesTurnedPixels(orientation: Int) throws {
    let data = try renderer.jpeg("Rechnung", quality: .clean, exifOrientation: orientation)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let size = orientation < 5 ? [2480, 3508] : [3508, 2480]
    #expect([properties[kCGImagePropertyPixelWidth] as? Int, properties[kCGImagePropertyPixelHeight] as? Int] == size)
    #expect(properties[kCGImagePropertyOrientation] as? Int == orientation)

    // Turned back by the system, the text is where it was: at the top left.
    let upright = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 100,
    ] as CFDictionary))
    #expect(upright.width < upright.height)
    #expect(try darkness(of: upright, CGRect(x: 0, y: 0, width: 0.5, height: 0.2)) > 0)
    // Without the edge, which the system blends with black when it turns a small image.
    for empty in [CGRect(x: 0.5, y: 0, width: 0.45, height: 0.95), CGRect(x: 0, y: 0.5, width: 0.95, height: 0.45)] {
        #expect(try darkness(of: upright, empty) == 0)
    }
}

/// How many pixels of a part are clearly darker than paper. The part is given in shares of
/// the image, from the top left.
private func darkness(of image: CGImage, _ part: CGRect) throws -> Int {
    let width = Double(image.width), height = Double(image.height)
    let cut = try #require(image.cropping(to: CGRect(
        x: part.minX * width, y: part.minY * height, width: part.width * width, height: part.height * height)))
    var pixels = [UInt8](repeating: 0, count: cut.width * cut.height)
    let context = try #require(CGContext(
        data: &pixels, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: cut.width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
    return pixels.count { $0 < 230 }
}

@Test func drawsOnePageOfA4ForEachText() throws {
    let data = try renderer.pdf(["Eins", "Zwei", "Drei"], quality: .clean, textLayer: nil)
    let provider = try #require(CGDataProvider(data: data as CFData))
    let document = try #require(CGPDFDocument(provider))
    #expect(document.numberOfPages == 3)
    let box = try #require(document.page(at: 3)).getBoxRect(.mediaBox)
    #expect(abs(box.width - 595.2) < 0.1 && abs(box.height - 841.9) < 0.1)
}

@Test func refusesWhatItCannotDraw() {
    #expect(throws: SampleRenderer.RenderingError.invalidOrientation) {
        try renderer.jpeg("Rechnung", quality: .clean, exifOrientation: 9)
    }
    #expect(throws: SampleRenderer.RenderingError.textDoesNotFit) {
        try renderer.jpeg(String(repeating: "Rechnung\n", count: 200), quality: .clean, exifOrientation: 1)
    }
}
