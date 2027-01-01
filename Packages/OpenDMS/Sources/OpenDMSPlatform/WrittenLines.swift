import Accelerate
import CoreVideo

/// Finds lines of writing in an image without reading them. That shows what Vision leaves out.
enum WrittenLines {
    /// Neighboring parts of one line, from left to right. In pixels, from the top left.
    struct Line {
        var parts: [CGRect]
        var bounds: CGRect { parts.dropFirst().reduce(parts[0]) { $0.union($1) } }
        /// About as high as a capital letter or more. Few parts are lower because they contain
        /// only letters such as "n".
        var height: Double { parts.map { Double($0.height) }.sorted()[parts.count * 3 / 4] }
    }

    /// The width of one part, in pixels: a few letters.
    private static let step = 40
    /// How much light and dark differ in writing, from 0 to 255.
    private static let contrast: Float = 70
    /// In pixels. Lower is dirt or a ruled line, higher is a picture or a frame.
    private static let heights = 8...80
    /// A line has at least this many parts.
    private static let minimumParts = 3

    static func find(in image: CVPixelBuffer) -> [Line] {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let start = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(image), columns = width / step

        // Writing changes between light and dark along a row. A ruled line and a shadow do not.
        // Such rows that follow each other are a part of a line.
        var parts = [[CGRect]](repeating: [], count: columns)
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
                        if heights.contains(y - first[column]) {
                            parts[column].append(CGRect(
                                x: column * step, y: first[column], width: step, height: y - first[column]))
                        }
                        first[column] = -1
                    }
                }
            }
        }
        return lines(from: parts)
    }

    /// How much the page is tilted: how far a line goes down for each pixel to the right, at most
    /// 0.1. With the right value, the lower ends of most letters are at the same few heights.
    static func slope(of lines: [Line]) -> Double {
        let ends = lines.flatMap(\.parts).map { (x: Double($0.midX), y: Double($0.maxY)) }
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
    private static func lines(from parts: [[CGRect]]) -> [Line] {
        var done: [Line] = [], open: [Line] = []
        for column in parts {
            var next: [Line] = [], rest = open
            for part in column {
                // Both are in order from top to bottom, so only the first ones can fit.
                while let line = rest.first, line.parts[line.parts.count - 1].maxY <= part.minY {
                    done.append(rest.removeFirst())
                }
                if let line = rest.first, overlap(line.parts[line.parts.count - 1], part) >= 0.5 {
                    next.append(Line(parts: rest.removeFirst().parts + [part]))
                } else {
                    next.append(Line(parts: [part]))
                }
            }
            done += rest
            open = next
        }
        return (done + open).filter { $0.parts.count >= minimumParts }
    }

    /// The common height of two neighbors, as a share of the lower one.
    private static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        (min(a.maxY, b.maxY) - max(a.minY, b.minY)) / min(a.height, b.height)
    }
}
