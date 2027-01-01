import CoreGraphics
import Testing
@testable import OpenDMSPlatform

/// Letters are 20 pixels wide and 40 high.
private func line(_ text: String, x: Double, y: Double = 100) -> ReadLine {
    ReadLine(
        text: text, start: CGPoint(x: x, y: y), end: CGPoint(x: x + Double(text.count) * 20, y: y), height: 40,
        distance: 100)
}

/// The places where there is ink: each letter.
private func ink(_ lines: [ReadLine]) -> [CGPoint] {
    lines.flatMap { line in
        line.text.enumerated().filter { $0.element != " " }
            .map { CGPoint(x: line.start.x + Double($0.offset) * 20 + 10, y: line.start.y) }
    }
}

private func merge(_ old: [ReadLine], _ new: [ReadLine], unread: [ReadLine]? = nil) -> [String] {
    ReadLine.merge(old, with: new, unread: ink(unread ?? old), ink: ink(old + new), slope: 0).map(\.text)
}

// MARK: Reading again

/// Whatever the reason is that only a piece came back: nothing that was read may be lost.
@Test(arguments: ["Summe", "04.02.2026", "17,50"])
func keepsALineIfOnlyAPieceOfItWasReadAgain(piece: String) {
    let row = line("Summe  04.02.2026  17,50", x: 200)
    let x = 200 + Double(row.text.range(of: piece).map { row.text.distance(from: row.text.startIndex, to: $0.lowerBound) } ?? 0) * 20
    #expect(merge([row], [line(piece, x: x)]) == [row.text])
}

/// In a wide row, an amount is only a small share.
@Test func keepsALongLineIfItsAmountWasNotReadAgain() {
    let start = "Wartung der Heizung im Erdgeschoss und im Keller am 04.02.2026"
    let row = line(start + "  7,5", x: 200)
    #expect(merge([row], [line(start, x: 200)]) == [row.text])
}

@Test func replacesALineByItsPieces() {
    let old = line("Sunne  04.O2.2026  I7,5O", x: 200)
    let new = [line("Summe", x: 200), line("04.02.2026", x: 340), line("17,50", x: 580)]
    #expect(merge([old], new) == ["Summe", "04.02.2026", "17,50"])
}

@Test func replacesPiecesByTheirLine() {
    let old = [line("Sunne", x: 200), line("17,5O", x: 580)]
    #expect(merge(old, [line("Summe  04.02.2026  17,50", x: 200)]) == ["Summe  04.02.2026  17,50"])
}

/// The long new line repeats one old line as a whole, but only the start of another one.
@Test func losesNothingIfLinesOverlap() {
    let old = [line("Summe", x: 200), line("17,50 Euro am 03.02.2026", x: 400)]
    let merged = merge(old, [line("Summe     17,50", x: 200)]).joined(separator: " ")
    #expect(merged.contains("Summe") && merged.contains("17,50 Euro am 03.02.2026"))
}

/// The ends of a word can lie in parts of `WrittenLines` that are empty except for a few pixels.
@Test func replacesALineWhoseEndsAreAlmostEmpty() {
    func small(_ text: String, to x: Double) -> ReadLine {
        ReadLine(text: text, start: CGPoint(x: 220, y: 100), end: CGPoint(x: x, y: 100), height: 26, distance: 100)
    }
    let ink = stride(from: 220.0, through: 460, by: 40).map { CGPoint(x: $0, y: 100) }
    let merged = ReadLine.merge(
        [small("sne sun dos", to: 455)], with: [small("von uns aus", to: 443)], unread: ink, ink: ink, slope: 0)
    #expect(merged.map(\.text) == ["von uns aus"])
}

@Test func keepsWhatWasReadWellAtFirst() {
    let old = [line("Betreff", x: 200), line("klein", x: 200, y: 300)]
    let new = [line("Betrefi", x: 200), line("Klein", x: 200, y: 300)]
    #expect(merge(old, new, unread: [old[1]]) == ["Betreff", "Klein"])
}
