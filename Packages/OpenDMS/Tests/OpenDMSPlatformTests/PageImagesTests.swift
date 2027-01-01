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

// MARK: Forms that Core Graphics does not write

/// A PDF whose page draws `X`, object 4. `objects` are the first ones after the page.
private func handmadePDF(_ objects: [String]) throws -> CGPDFDocument {
    func stream(_ properties: String, _ content: String) -> String {
        "<<\(properties)/Length \(content.utf8.count)>>\nstream\n\(content)\nendstream"
    }
    let objects = [
        "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>",
        "<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]/Contents 5 0 R/Resources<</XObject<</X 6 0 R/I 4 0 R>>>>>>",
        stream("/Type/XObject/Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray", "0"),
        stream("", "/X Do"),
    ] + objects.map { object in
        let parts = object.split(separator: "|", omittingEmptySubsequences: false)
        return stream("/Type/XObject/Subtype/Form/BBox[0 0 600 800]\(parts[0])", String(parts[1]))
    }
    var text = "%PDF-1.5\n", offsets: [Int] = []
    for (index, object) in objects.enumerated() {
        offsets.append(text.utf8.count)
        text += "\(index + 1) 0 obj\n\(object)\nendobj\n"
    }
    let table = text.utf8.count
    text += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for offset in offsets { text += String(repeating: "0", count: 10 - "\(offset)".count) + "\(offset) 00000 n \n" }
    text += "trailer <</Size \(objects.count + 1)/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF\n"
    let provider = try #require(CGDataProvider(data: Data(text.utf8) as CFData))
    return try #require(CGPDFDocument(provider))
}

@Test func usesTheResourcesOfThePageForAFormWithout() throws {
    let document = try handmadePDF(["|q 600 0 0 400 0 0 cm /I Do Q"])
    #expect(try isClose(PageImages.share(of: #require(document.page(at: 1))), 0.5))
}

/// Ten times itself, on eight levels: a hundred million forms. Nobody knows what else is on such
/// a page, so it is read like a scan.
@Test(.timeLimit(.minutes(1)))
func endsForAFormThatContainsItself() throws {
    let content = String(repeating: "/X Do ", count: 10)
    let document = try handmadePDF(["/Resources<</XObject<</X 6 0 R>>>>|\(content)"])
    let page = try #require(document.page(at: 1))
    var share = 1.0
    let time = ContinuousClock().measure { share = PageImages.share(of: page) }
    #expect(share == 1 && time < .seconds(2))
}

@Test func stopsLookingWhenCancelled() async throws {
    let isEmpty = try await Task {
        let document = try handmadePDF(["|q 600 0 0 400 0 0 cm /I Do Q"])
        let page = try #require(document.page(at: 1))
        withUnsafeCurrentTask { $0?.cancel() }
        return PageImages.share(of: page) == 0
    }.value
    #expect(isEmpty)
}
