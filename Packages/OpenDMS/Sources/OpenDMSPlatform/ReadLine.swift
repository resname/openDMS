import CoreGraphics

/// A line of text and its place on the page, in pixels, from the top left. Lines can be tilted.
struct ReadLine {
    let text: String
    let start, end: CGPoint
    let height: Double
    /// How far the line is from the edge of the part in which it was read.
    let distance: Double

    private var center: CGPoint { CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2) }
    private var length: Double { max(hypot(end.x - start.x, end.y - start.y), 1) }

    /// - Parameter point: In the middle of a part of a written line. The writing can start at the
    ///   edge of that part.
    func contains(_ point: CGPoint) -> Bool {
        let x = point.x - start.x, y = point.y - start.y
        let direction = CGVector(dx: (end.x - start.x) / length, dy: (end.y - start.y) / length)
        let along = x * direction.dx + y * direction.dy, across = y * direction.dx - x * direction.dy
        let margin = max(height / 2, WrittenLines.partWidth / 2)
        return along >= -margin && along <= length + margin && abs(across) <= height * 0.6
    }

    /// Whether both show the same writing, or one shows a piece of the other.
    private func isSame(as other: ReadLine) -> Bool {
        length < other.length ? other.contains(center) : contains(other.center)
    }

    // MARK: Reading again

    /// Lines in the overlap of two parts are read twice. The one that is further away from an
    /// edge stays, because the other one can be cut.
    static func withoutRepetitions(_ lines: [ReadLine]) -> [ReadLine] {
        lines.sorted { $0.distance > $1.distance }.reduce(into: []) { result, line in
            if !result.contains(where: { $0.isSame(as: line) }) { result.append(line) }
        }
    }

    /// Puts new lines in the place of the old ones that they repeat, row by row, so that an amount
    /// follows what it belongs to. All other lines stay in the order of Vision, so that small print
    /// does not run into the sentences of the letter beside it.
    ///
    /// An old line only goes if new lines that stay show all of it. New lines can be pieces of it.
    /// - Parameter unread: Points in the lines that should be read again.
    /// - Parameter ink: Points in all written lines.
    static func merge(
        _ old: [ReadLine], with new: [ReadLine], unread: [CGPoint], ink: [CGPoint], slope: Double
    ) -> [ReadLine] {
        func show(_ lines: [ReadLine], _ points: [CGPoint]) -> Bool {
            // One can be dirt beside the line.
            let hidden = points.count { point in !lines.contains { $0.contains(point) } }
            return hidden <= 1 && hidden * 10 <= points.count && !points.isEmpty
        }
        let inkOfOld = old.map { line in ink.filter(line.contains) }
        // What was read well at first stays.
        var new = new.filter { line in
            unread.contains(where: line.contains) || !old.contains { $0.isSame(as: line) }
        }.map { line in (line: line, ink: ink.filter(line.contains)) }

        var goes: [Bool] = []
        while true {
            goes = old.indices.map { show(new.map(\.line), inkOfOld[$0]) }
            // What an old line that stays already shows must not be there twice. Without these new
            // lines, more old ones can stay.
            let staying = old.indices.filter { !goes[$0] }.map { old[$0] }
            let needed = new.filter { !show(staying, $0.ink) }
            if needed.count == new.count { break }
            new = needed
        }

        let lines = new.map(\.line)
        guard let top = lines.map(\.center.y).min() else { return old }
        let place = goes.firstIndex(of: true) ?? old.lastIndex { $0.center.y < top }.map { $0 + 1 } ?? 0
        func staying(_ range: Range<Int>) -> [ReadLine] { range.filter { !goes[$0] }.map { old[$0] } }
        return staying(0..<place) + rows(of: lines, slope: slope) + staying(place..<old.count)
    }

    private static func rows(of lines: [ReadLine], slope: Double) -> [ReadLine] {
        // The page can be tilted, so heights are compared at its left edge.
        func y(_ line: ReadLine) -> Double { line.center.y - line.center.x * slope }
        var rows: [[ReadLine]] = []
        for line in lines.sorted(by: { y($0) < y($1) }) {
            if let first = rows.last?.first, y(line) - y(first) < min(first.height, line.height) / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.start.x < $1.start.x } }
    }
}
