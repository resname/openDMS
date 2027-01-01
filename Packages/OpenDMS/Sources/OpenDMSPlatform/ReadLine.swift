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

    // MARK: Labels and values

    /// Joins labels with the values beside them, as in `Kundennummer 55512` above `Datum 12.03.2026`.
    /// Vision returns such a block as two columns: first all labels, then all values.
    ///
    /// Only pairs of short pieces count, and only if there are two with the same left edges, so
    /// that an address stays apart from the block beside it, and a column of text from the next.
    /// A value with another value to its right is in a row of a table, such as `Gutschrift`,
    /// `28.01.2026`, `20,00`, and stays apart too.
    static func joiningLabels(in lines: [ReadLine], slope: Double) -> [ReadLine] {
        // As if the page were not tilted. A block is too low for a difference from left to right.
        func y(_ line: ReadLine) -> Double { line.start.y - line.start.x * slope }
        func areInOneRow(_ first: ReadLine, _ second: ReadLine) -> Bool {
            abs(y(first) - y(second)) < min(first.height, second.height) / 2
        }
        /// Another value to the right, without a label between them.
        func isFollowedByValue(_ line: ReadLine) -> Bool {
            let right = lines.filter { $0.start.x > line.end.x && areInOneRow($0, line) }
            return right.contains { value in
                value.isValue && !right.contains { $0.isLabel && $0.end.x < value.start.x }
            }
        }

        let pairs = lines.indices.compactMap { value -> (label: Int, value: Int)? in
            let line = lines[value]
            guard line.isValue, !isFollowedByValue(line) else { return nil }
            // What stands next to it on the left.
            let label = lines.indices.filter { index in
                lines[index].start.x < line.start.x && areInOneRow(lines[index], line)
            }.max { lines[$0].end.x < lines[$1].end.x }
            guard let label, lines[label].isLabel, line.start.x - lines[label].end.x < line.height * 12 else { return nil }
            return (label, value)
        }
        let isBlock = pairs.map { pair in
            pairs.contains { other in
                let distance = abs(y(lines[other.label]) - y(lines[pair.label])), height = lines[pair.label].height
                return other.label != pair.label && distance < height * 5
                    && abs(lines[other.label].start.x - lines[pair.label].start.x) < height / 2
                    && abs(lines[other.value].start.x - lines[pair.value].start.x) < height / 2
            }
        }
        let values = Dictionary(zip(pairs, isBlock).filter(\.1).map { ($0.0.label, $0.0.value) }) { first, _ in first }
        let joined = Set(values.values)
        return lines.indices.filter { !joined.contains($0) }.map { index in
            guard let value = values[index] else { return lines[index] }
            return ReadLine(
                text: lines[index].text + " " + lines[value].text, start: lines[index].start, end: lines[value].end,
                height: lines[index].height, distance: min(lines[index].distance, lines[value].distance))
        }
    }

    private var isShort: Bool { length < height * 12 }
    /// Such as `Fällig am`. Not `12345 Beispielstadt`.
    private var isLabel: Bool { isShort && text.first?.isLetter == true && !text.contains(where: \.isNumber) }
    /// Such as `55512`, `RE-4711` or `12. März 2026`. Not `Rechnungsnummer 4711`.
    private var isValue: Bool { isShort && text.prefix { !$0.isWhitespace }.contains(where: \.isNumber) }
}
