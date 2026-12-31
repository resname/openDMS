import CoreGraphics
import Foundation
import Testing
@testable import OpenDMSPlatform

private let paper = CGRect(x: 0, y: 0, width: 600, height: 800)

/// How much of a page images cover that `draw` puts on it.
private func share(cropBox: CGRect? = nil, _ draw: (CGContext, CGImage) throws -> Void) throws -> Double {
    let bitmap = try #require(CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    let image = try #require(bitmap.makeImage())
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    var box = paper
    let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
    var crop = cropBox ?? paper
    context.beginPDFPage([kCGPDFContextCropBox: Data(bytes: &crop, count: MemoryLayout<CGRect>.size)] as CFDictionary)
    try draw(context, image)
    context.endPDFPage()
    context.closePDF()
    let provider = try #require(CGDataProvider(data: data))
    return try PageImages.share(of: #require(CGPDFDocument(provider)?.page(at: 1)))
}

private func isClose(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.01 }

@Test func measuresImagesOnAPage() throws {
    #expect(try isClose(share { $0.draw($1, in: paper) }, 1))
    #expect(try isClose(share { _, _ in }, 0))
    #expect(try isClose(share { context, _ in context.fill([paper]) }, 0))
    // A logo.
    #expect(try isClose(share { $0.draw($1, in: CGRect(x: 50, y: 700, width: 120, height: 80)) }, 0.02))
}

/// Many scanners cut a page into strips.
@Test func addsStripsUp() throws {
    #expect(try isClose(share { context, image in
        for y in stride(from: 0, to: 800, by: 100) { context.draw(image, in: CGRect(x: 0, y: y, width: 600, height: 100)) }
    }, 1))
}

@Test func respectsTransformsAndTheirEnd() throws {
    #expect(try isClose(share { context, image in
        context.saveGState()
        context.scaleBy(x: 0.1, y: 0.1)
        context.restoreGState()
        context.translateBy(x: 600, y: 0)
        context.rotate(by: .pi / 2)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 800, height: 300))
    }, 0.5))
}

@Test func countsOnlyWhatIsVisible() throws {
    #expect(try isClose(share { $0.draw($1, in: paper.offsetBy(dx: 0, dy: 600)) }, 0.25))
    #expect(try isClose(share(cropBox: CGRect(x: 0, y: 0, width: 300, height: 800)) { $0.draw($1, in: paper) }, 1))
}

/// Programs that add a stamp often wrap the old page into a form.
@Test func looksIntoForms() throws {
    #expect(try isClose(share { context, image in
        let layer = try #require(CGLayer(context, size: paper.size, auxiliaryInfo: nil))
        try #require(layer.context).draw(image, in: paper)
        context.draw(layer, in: CGRect(x: 0, y: 0, width: 600, height: 400))
    }, 0.5))
}
