import Accelerate
import CoreVideo

/// Finds lines of writing in an image without reading them. That shows what Vision leaves out.
enum WrittenLines {
    /// Neighboring parts of one line, from left to right. In pixels, from the top left.
    struct Line {
        var parts: [Part]
        /// A single short word, such as an amount. It can also be dirt or a piece of something.
        var isShort = false

        var bounds: CGRect { parts.dropFirst().reduce(parts[0].area) { $0.union($1.area) } }
        /// About as high as a capital letter or more. Few parts are lower because they contain
        /// only letters such as "n".
        var height: Double { parts.map { Double($0.area.height) }.sorted()[parts.count * 3 / 4] }

        /// Whether the parts are about equally high, lie on a straight line, and are not only
        /// strokes. Signatures, stamps, pictures, and the boxes of forms are not like that.
        var isText: Bool {
            // For example a comma at the end.
            let height = height, exceptions = max(parts.count / 4, 1)
            guard parts.count(where: \.isStrokes) * 2 < parts.count,
                  parts.count(where: { $0.area.height < height / 2 }) <= exceptions
            else { return false }
            let x = parts.reduce(0) { $0 + $1.area.midX } / Double(parts.count)
            let y = parts.reduce(0) { $0 + $1.area.maxY } / Double(parts.count)
            let square = parts.reduce(0) { $0 + ($1.area.midX - x) * ($1.area.midX - x) }
            let slope = parts.reduce(0) { $0 + ($1.area.midX - x) * ($1.area.maxY - y) } / max(square, 1)
            return parts.count { abs($0.area.maxY - y - ($0.area.midX - x) * slope) >= height * 0.3 } <= exceptions
        }

        /// Several words, or a long one. What is less flat is often a piece of a picture.
        var isFlat: Bool { bounds.width >= height * 8 }
    }

    struct Part {
        var area: CGRect
        /// The same from top to bottom, such as the boxes of a form and bar codes.
        var isStrokes: Bool
    }

    /// How much light and dark differ in writing, from 0 to 255.
    private static let contrast: Float = 70

    static func find(in image: CVPixelBuffer) -> [Line] {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        // A few letters wide. Lower is dirt or a ruled line, higher is a picture or a frame.
        let long = lines(from: parts(in: image, step: 40, heights: 8...80)).filter { $0.parts.count >= 3 }
        // Short words in small type would need luck to fill three of those.
        let places = long.map(\.bounds)
        let short = lines(from: parts(in: image, step: 20, heights: 8...32)).filter { line in
            let bounds = line.bounds
            return bounds.width >= bounds.height * 1.5 && !places.contains(where: bounds.intersects)
        }
        return long + short.map { Line(parts: $0.parts, isShort: true) }
    }

    /// Writing changes between light and dark along a row. A ruled line and a shadow do not.
    /// Such rows that follow each other are a part of a line.
    /// - Parameter step: The width of a part, in pixels.
    /// - Returns: For each column of this width, from top to bottom.
    private static func parts(in image: CVPixelBuffer, step: Int, heights: ClosedRange<Int>) -> [[Part]] {
        guard let start = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(image), columns = width / step

        func isStrokes(_ column: Int, _ rows: Range<Int>) -> Bool {
            let inner = [1, 2, 3].map { start + (rows.lowerBound + rows.count * $0 / 4) * bytesPerRow + column * step * 4 + 1 }
            let values = inner.map { row in (0..<step).map { Int(row[$0 * 4]) } }
            let limit = values.joined().reduce(0, +) / (3 * step)
            // Scans are not perfect.
            return (0..<step).count { x in Set(values.map { $0[x] < limit }).count > 1 } * 10 <= step
        }

        var parts = [[Part]](repeating: [], count: columns)
        var first = [Int](repeating: -1, count: columns)
        var row = [Float](repeating: 0, count: width)
        for y in stride(from: 0, through: height + 1, by: 2) {
            if y < height { vDSP_vfltu8(start + y * bytesPerRow + 1, 4, &row, 1, vDSP_Length(width)) }
            row.withUnsafeBufferPointer { row in
                for column in 0..<columns {
                    var light: Float = 0, dark: Float = 0
                    if y < height, let part = row.baseAddress.map({ $0 + column * step }) {
                        vDSP_maxv(part, 1, &light, vDSP_Length(step))
                        vDSP_minv(part, 1, &dark, vDSP_Length(step))
                    }
                    if light - dark >= contrast {
                        if first[column] < 0 { first[column] = y }
                    } else if first[column] >= 0 {
                        let rows = first[column]..<y
                        if heights.contains(rows.count) {
                            parts[column].append(Part(
                                area: CGRect(x: column * step, y: rows.lowerBound, width: step, height: rows.count),
                                isStrokes: isStrokes(column, rows)))
                        }
                        first[column] = -1
                    }
                }
            }
        }
        return parts
    }

    /// How much the page is tilted: how far a line goes down for each pixel to the right, at most
    /// 0.1. With the right value, the lower ends of most letters are at the same few heights.
    static func slope(of lines: [Line]) -> Double {
        let ends = lines.flatMap(\.parts).map { (x: Double($0.area.midX), y: Double($0.area.maxY)) }
        guard let width = ends.map(\.x).max(), let height = ends.map(\.y).max() else { return 0 }
        let margin = width * 0.11
        var counts = [Int](repeating: 0, count: Int((height + 2 * margin) / 2) + 2)
        func sharpness(_ slope: Double) -> Int {
            for index in counts.indices { counts[index] = 0 }
            for end in ends { counts[Int((end.y - end.x * slope + margin) / 2)] += 1 }
            return counts.reduce(0) { $0 + $1 * $1 }
        }
        func best(_ slopes: [Double]) -> Double {
            slopes.map { (slope: $0, sharpness: sharpness($0)) }.max { $0.sharpness < $1.sharpness }?.slope ?? 0
        }
        let rough = best((-50...50).map { Double($0) * 0.002 })
        return best((-4...4).map { rough + Double($0) * 0.0005 })
    }

    /// Joins parts that lie side by side.
    private static func lines(from parts: [[Part]]) -> [Line] {
        var done: [Line] = [], open: [Line] = []
        for column in parts {
            var next: [Line] = [], rest = open
            for part in column {
                // Both are in order from top to bottom, so only the first ones can fit.
                while let line = rest.first, line.parts[line.parts.count - 1].area.maxY <= part.area.minY {
                    done.append(rest.removeFirst())
                }
                if let line = rest.first, overlap(line.parts[line.parts.count - 1].area, part.area) >= 0.5 {
                    next.append(Line(parts: rest.removeFirst().parts + [part]))
                } else {
                    next.append(Line(parts: [part]))
                }
            }
            done += rest
            open = next
        }
        return done + open
    }

    /// The common height of two neighbors, as a share of the lower one.
    private static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        (min(a.maxY, b.maxY) - max(a.minY, b.minY)) / min(a.height, b.height)
    }
}
