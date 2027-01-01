import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Draws a text as an A4 page at 2480 × 3508 pixels, like a phone scan.
///
/// The same input always gives the same file. Nothing is written to disk.
public struct SampleRenderer: Sendable {
    public enum Quality: Sendable {
        case clean
        /// Slightly tilted and blurred, with a shadow.
        case photo
        /// Like a bad copy: readable, but some letters and digits are easily taken for others.
        case worn
        /// Low resolution, little contrast and heavy noise.
        case poor
    }

    public enum RenderingError: Error {
        case textDoesNotFit, invalidOrientation, failed
    }

    static let size = CGSize(width: 2480, height: 3508)
    private static let dotsPerInch = 300.0
    private static let bounds = CGRect(origin: .zero, size: size)

    public init() {}

    /// - Parameter exifOrientation: How the camera was held, from 1 to 8. The pixels are
    ///   stored turned, and the file says how to turn them back.
    public func jpeg(_ text: String, quality: Quality, exifOrientation: Int) throws -> Data {
        guard let orientation = CGImagePropertyOrientation(rawValue: UInt32(clamping: exifOrientation))
        else { throw RenderingError.invalidOrientation }
        let image = try Self.turned(Self.page(text, quality), for: orientation)
        return try Self.jpeg(image, properties: [kCGImagePropertyOrientation: exifOrientation])
    }

    /// Every page is one image, like in a scanned document.
    ///
    /// - Parameter textLayer: Invisible text that is put on every page, as scan apps do.
    public func pdf(_ pages: [String], quality: Quality, textLayer: String?) throws -> Data {
        let data = NSMutableData()
        let scale = 72 / Self.dotsPerInch
        var paper = Self.bounds.applying(CGAffineTransform(scaleX: scale, y: scale))
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &paper, nil)
        else { throw RenderingError.failed }
        for text in pages {
            // An image that comes from a JPEG is stored as this JPEG.
            let jpeg = try Self.jpeg(Self.page(text, quality), properties: [:])
            guard let provider = CGDataProvider(data: jpeg as CFData), let image = CGImage(
                jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { throw RenderingError.failed }
            context.beginPDFPage(nil)
            context.draw(image, in: paper)
            if let textLayer {
                context.scaleBy(x: scale, y: scale)
                context.setTextDrawingMode(.invisible)
                try Self.draw(textLayer, in: context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return Self.withFixedTime(data as Data)
    }

    /// Replaces the time of creation and the identifier that is made from it. Both are at the
    /// end of the file and keep their length.
    private static func withFixedTime(_ data: Data) -> Data {
        var data = data
        guard let dates = data.range(of: Data("/CreationDate".utf8), options: .backwards),
              let identifier = data.range(of: Data("/ID".utf8), options: .backwards)
        else { return data }
        for date in data.ranges(of: Data("(D:".utf8)) where date.lowerBound > dates.lowerBound {
            data.replaceSubrange(date.upperBound..<date.upperBound + 14, with: Data("20260101000000".utf8))
        }
        var isInside = false
        for index in identifier.upperBound..<data.endIndex {
            switch data[index] {
            case UInt8(ascii: "<"): isInside = true
            case UInt8(ascii: ">"): isInside = false
            default: if isInside { data[index] = UInt8(ascii: "0") }
            }
        }
        return data
    }

    // MARK: Drawing

    private static func page(_ text: String, _ quality: Quality) throws -> CGImage {
        switch quality {
        case .clean:
            return try image { try draw(text, in: $0) }
        case .photo:
            let sheet = try image { try draw(text, in: $0, degrees: 1.5) }
            return try image {
                $0.draw(try blurred(sheet, radius: 1.5), in: bounds)
                try drawNoise(in: $0, strength: 0.06)
                try drawShadow(in: $0, darkness: 0.45)
            }
        case .worn:
            let sheet = try image { try draw(text, in: $0, degrees: 1.5, gray: 0.3) }
            return try coarse(sheet, factor: 5, blur: 0.7, noise: 0.2, shadow: 0.45)
        case .poor:
            let sheet = try image { try draw(text, in: $0, degrees: 4, gray: 0.45) }
            return try coarse(sheet, factor: 6, blur: 0.8, noise: 0.4, shadow: 0.7)
        }
    }

    /// Loses the details that a lower resolution cannot show.
    private static func coarse(
        _ sheet: CGImage, factor: Double, blur: Double, noise: Double, shadow: Double
    ) throws -> CGImage {
        let small = try image(size: CGSize(width: size.width / factor, height: size.height / factor)) {
            $0.interpolationQuality = .medium
            $0.draw(sheet, in: CGRect(origin: .zero, size: CGSize(width: $0.width, height: $0.height)))
        }
        return try image {
            $0.draw(try blurred(small, radius: blur), in: bounds)
            try drawNoise(in: $0, strength: noise)
            try drawShadow(in: $0, darkness: shadow)
        }
    }

    /// A white image in shades of gray.
    private static func image(size: CGSize = size, _ draw: (CGContext) throws -> Void) throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw RenderingError.failed }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        try draw(context)
        guard let image = context.makeImage() else { throw RenderingError.failed }
        return image
    }

    /// In 11 points with wide margins, turned around the center of the page.
    private static func draw(_ text: String, in context: CGContext, degrees: Double = 0, gray: Double = 0) throws {
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 11 * dotsPerInch / 72, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let area = CGPath(rect: bounds.insetBy(dx: 260, dy: 300), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), area, nil)
        guard CTFrameGetVisibleStringRange(frame).length == text.utf16.count else { throw RenderingError.textDoesNotFit }

        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: degrees * .pi / 180)
        context.translateBy(x: -bounds.midX, y: -bounds.midY)
        CTFrameDraw(frame, context)
    }

    /// From light in one corner to dark in the opposite one.
    private static func drawShadow(in context: CGContext, darkness: Double) throws {
        let colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: darkness)] as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0.2, 1])
        else { throw RenderingError.failed }
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: bounds.maxY), end: CGPoint(x: bounds.maxX, y: 0),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// The same grain on every page and in every run.
    private static func drawNoise(in context: CGContext, strength: Double) throws {
        let side = 512
        var generator = SplitMix64(state: 1)
        let grain = Data((0..<side * side).map { _ in UInt8(truncatingIfNeeded: generator.next()) })
        guard let provider = CGDataProvider(data: grain as CFData), let tile = CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw RenderingError.failed }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(strength)
        context.draw(tile, in: CGRect(x: 0, y: 0, width: side, height: side), byTiling: true)
    }

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    // MARK: Images

    private static func blurred(_ image: CGImage, radius: Double) throws -> CGImage {
        let input = CIImage(cgImage: image)
        return try rendered(input.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: input.extent))
    }

    /// The pixels as a camera stores them that needs `orientation` to show them upright.
    private static func turned(_ image: CGImage, for orientation: CGImagePropertyOrientation) throws -> CGImage {
        let inverse: CGImagePropertyOrientation = switch orientation {
        case .up: .up
        case .left: .right
        case .right: .left
        // Turning by half and every reflection undo themselves.
        default: orientation
        }
        return inverse == .up ? image : try rendered(CIImage(cgImage: image).oriented(inverse))
    }

    private static func rendered(_ image: CIImage) throws -> CGImage {
        // Graphics processors differ in the last digit.
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let result = context.createCGImage(
            image, from: image.extent, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        else { throw RenderingError.failed }
        return result
    }

    private static func jpeg(_ image: CGImage, properties: [CFString: Any]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw RenderingError.failed }
        CGImageDestinationAddImage(
            destination, image, properties.merging([kCGImageDestinationLossyCompressionQuality: 0.8]) { $1 } as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw RenderingError.failed }
        return data as Data
    }
}
