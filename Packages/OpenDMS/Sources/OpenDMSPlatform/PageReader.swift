import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Reads one page with Vision, and reads again in parts what Vision leaves out.
///
/// Vision makes a page smaller before it looks for text. Type below about 1 % of the long side,
/// such as the small print of a bank statement or everything on a long receipt, is then lost
/// or misread. Small type with much empty space around it is sometimes lost as a whole. Neither
/// is reported as an error. In a small part of the page, the same type is large enough.
struct PageReader {
    /// As shares of the long side: type that Vision misreads on a whole page, measured by
    /// `WrittenLines`, and the lines that Vision reports for it, which are higher.
    private static let smallType = 0.0082, smallLine = 0.0115
    /// Of the parts, in pixels. They overlap, so that every line is whole in at least one of them,
    /// even if the page is tilted.
    private static let height = 1200.0, overlap = 200.0

    private let request: RecognizeTextRequest
    private let willRead: @Sendable (CGRect) -> Void

    /// - Parameter willRead: Called with every part of the page before Vision gets it. For tests.
    init(willRead: @escaping @Sendable (CGRect) -> Void = { _ in }) {
        self.willRead = willRead
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "de-DE"), Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = true
        self.request = request
    }

    /// One line of text for each line on the page, from top to bottom. Not complete if the page
    /// has clearly more writing than was read.
    func read(_ image: CVPixelBuffer) async throws -> (text: String, isComplete: Bool) {
        let page = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        let long = max(page.width, page.height)
        var read = try await lines(in: page, of: image, page)
        let written = WrittenLines.find(in: image)
        let missing = written.filter { line in
            let found = read.filter { $0.covers(line) }
            return found.isEmpty
                || line.height < Self.smallType * long && found.allSatisfy { $0.height < Self.smallLine * long }
        }
        guard !missing.isEmpty else { return (read.map(\.text).joined(separator: "\n"), true) }

        var new: [ReadLine] = []
        for part in Self.parts(with: missing, on: page) {
            try Task.checkCancellation()
            new += try await lines(in: part, of: image, page)
        }
        new = Self.withoutRepetitions(new.filter { line in missing.contains { line.covers($0) } })
        read = read.filter { old in !new.contains { $0.isSame(as: old) } } + new
        let lost = written.count { line in !read.contains { $0.covers(line) } }
        // One or two lines on a full page can be a logo or a signature.
        let isComplete = lost * 10 < written.count || lost < 3 && lost * 2 < written.count
        return (Self.text(of: read, slope: WrittenLines.slope(of: written)), isComplete)
    }

    // MARK: Parts

    /// Every column on its own: small type with much empty space around it is often lost. The
    /// gaps between columns are empty, so no word is cut.
    private static func parts(with lines: [WrittenLines.Line], on page: CGRect) -> [CGRect] {
        var ranges: [ClosedRange<Double>] = []
        for bounds in lines.map(\.bounds).sorted(by: { $0.minY < $1.minY }) {
            let range = max(bounds.minY - overlap / 2, 0)...min(bounds.maxY + overlap / 2, page.maxY)
            if let last = ranges.last, last.upperBound >= range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
        return ranges.flatMap { range in
            stride(from: range.lowerBound, to: max(range.upperBound - overlap, range.lowerBound + 1), by: height - overlap)
                .flatMap { y in
                    columns(in: CGRect(x: 0, y: y, width: page.width, height: min(height, page.maxY - y)), with: lines)
                }
        }
    }

    private static func columns(in part: CGRect, with lines: [WrittenLines.Line]) -> [CGRect] {
        var columns: [CGRect] = []
        for bounds in lines.map(\.bounds).filter(part.intersects).sorted(by: { $0.minX < $1.minX }) {
            let column = CGRect(x: bounds.minX - 20, y: part.minY, width: bounds.width + 40, height: part.height)
                .intersection(part)
            if let last = columns.last, last.maxX >= column.minX {
                columns[columns.count - 1] = last.union(column)
            } else {
                columns.append(column)
            }
        }
        return columns
    }

    // MARK: Lines

    /// In pixels, from the top left. Lines can be tilted.
    private struct ReadLine {
        let text: String
        let start, end: CGPoint
        let height: Double
        /// How far the line is from the edge of the part in which it was read.
        let distance: Double

        var center: CGPoint { CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2) }
        private var length: Double { max(hypot(end.x - start.x, end.y - start.y), 1) }

        func contains(_ point: CGPoint) -> Bool {
            let x = point.x - start.x, y = point.y - start.y
            let direction = CGVector(dx: (end.x - start.x) / length, dy: (end.y - start.y) / length)
            let along = x * direction.dx + y * direction.dy, across = y * direction.dx - x * direction.dy
            return along >= -height / 2 && along <= length + height / 2 && abs(across) <= height * 0.6
        }

        func covers(_ line: WrittenLines.Line) -> Bool {
            line.parts.count { contains(CGPoint(x: $0.midX, y: $0.midY)) } * 2 > line.parts.count
        }

        /// Whether both show the same writing, or one shows a piece of the other.
        func isSame(as other: ReadLine) -> Bool {
            length < other.length ? other.contains(center) : contains(other.center)
        }
    }

    private func lines(in part: CGRect, of image: CVPixelBuffer, _ page: CGRect) async throws -> [ReadLine] {
        willRead(part)
        var request = request
        request.regionOfInterest = NormalizedRect(
            x: part.minX / page.width, y: 1 - part.maxY / page.height,
            width: part.width / page.width, height: part.height / page.height)
        return try await request.perform(on: image, orientation: .up).map { found in
            func pixels(_ point: NormalizedPoint) -> CGPoint {
                CGPoint(x: part.minX + point.x * part.width, y: part.minY + (1 - point.y) * part.height)
            }
            func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
            let corners = [found.topLeft, found.bottomLeft, found.topRight, found.bottomRight].map(pixels)
            return ReadLine(
                text: found.transcript, start: middle(corners[0], corners[1]), end: middle(corners[2], corners[3]),
                height: hypot(corners[0].x - corners[1].x, corners[0].y - corners[1].y),
                distance: min((corners.map(\.y).min() ?? 0) - part.minY, part.maxY - (corners.map(\.y).max() ?? 0)))
        }
    }

    /// Lines in the overlap of two parts are read twice. The one that is further away from an
    /// edge stays, because the other one can be cut.
    private static func withoutRepetitions(_ lines: [ReadLine]) -> [ReadLine] {
        lines.sorted { $0.distance > $1.distance }.reduce(into: []) { result, line in
            if !result.contains(where: { $0.isSame(as: line) }) { result.append(line) }
        }
    }

    /// Row by row, so that the amount follows what it belongs to.
    private static func text(of lines: [ReadLine], slope: Double) -> String {
        // Heights are compared at the left edge of the page.
        func y(_ line: ReadLine) -> Double { line.center.y - line.center.x * slope }
        var rows: [[ReadLine]] = []
        for line in lines.sorted(by: { y($0) < y($1) }) {
            if let first = rows.last?.first, y(line) - y(first) < min(first.height, line.height) / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.start.x < $1.start.x } }.map(\.text).joined(separator: "\n")
    }
}
