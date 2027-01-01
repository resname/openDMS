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

// MARK: Labels and values

private func joined(_ lines: [ReadLine], slope: Double = 0) -> [String] {
    ReadLine.joiningLabels(in: lines, slope: slope).map(\.text)
}

private let address = [
    line("Frau Erika Mustermann", x: 200), line("Musterweg 1", x: 200, y: 160),
    line("12345 Beispielstadt", x: 200, y: 220),
]

/// Vision returns the address, then all labels, then all values.
@Test func joinsLabelsAndValues() {
    let labels = [
        line("Rechnungsnummer:", x: 1400), line("Kundennummer", x: 1400, y: 160),
        line("Rechnungsdatum:", x: 1400, y: 220), line("Fällig am", x: 1400, y: 280),
    ]
    let values = [
        line("RE-4711", x: 1800), line("55512", x: 1800, y: 160), line("12.03.2026", x: 1800, y: 220),
        line("26. März 2026", x: 1800, y: 280),
    ]
    #expect(joined(address + labels + values) == address.map(\.text) + [
        "Rechnungsnummer: RE-4711", "Kundennummer 55512", "Rechnungsdatum: 12.03.2026", "Fällig am 26. März 2026",
    ])
}

@Test func joinsLabelsOnATiltedPage() {
    func tilted(_ text: String, _ x: Double, _ y: Double) -> ReadLine {
        ReadLine(
            text: text, start: CGPoint(x: x - y * 0.05, y: y + x * 0.05),
            end: CGPoint(x: x - y * 0.05 + 200, y: y + (x + 200) * 0.05), height: 40, distance: 100)
    }
    let lines = [
        tilted("Datum", 1400, 300), tilted("Fällig am", 1400, 360), tilted("12.03.2026", 1900, 300),
        tilted("26.03.2026", 1900, 360),
    ]
    #expect(joined(lines, slope: 0.05) == ["Datum 12.03.2026", "Fällig am 26.03.2026"])
}

/// Names of people are values, too, but look like the address of the reader.
@Test func joinsLabelsAroundAnotherRow() {
    let lines = [
        line("Kundennummer", x: 1400), line("Bearbeiter", x: 1400, y: 160), line("Datum", x: 1400, y: 220),
        line("55512", x: 1800), line("Herr Beispiel", x: 1800, y: 160), line("12.03.2026", x: 1800, y: 220),
    ]
    #expect(joined(lines) == ["Kundennummer 55512", "Bearbeiter", "Datum 12.03.2026", "Herr Beispiel"])
}

private func table(_ rows: [[String]], x: [Double]) -> [ReadLine] {
    rows.enumerated().flatMap { row, texts in
        zip(texts, x).map { line($0, x: $1, y: 100 + Double(row) * 60) }
    }
}

/// `Gutschrift 28.01.2026` would look like the title of the document.
@Test(arguments: [
    [["02.01.2026", "Lastschrift", "02.01.2026", "45,00"], ["28.01.2026", "Gutschrift", "28.01.2026", "20,00"],
     ["30.01.2026", "Kartenzahlung", "30.01.2026", "12,50"]],
    [["1", "Rechnung", "12.01.2026", "100,00"], ["2", "Zahlung", "26.01.2026", "40,00"],
     ["3", "Mahnung", "12.02.2026", "60,00"]],
])
func keepsTheRowsOfATableWithMoreColumns(rows: [[String]]) {
    for columns in [rows, rows.map { Array($0.dropFirst()) }] {
        let lines = table(columns, x: columns[0].count == 4 ? [200, 600, 1000, 1400] : [600, 1000, 1400])
        #expect(joined(lines) == lines.map(\.text))
    }
}

/// Another label stands between the two values of a row.
@Test func joinsLabelsInTwoBlocksSideBySide() {
    let lines = table(
        [["Datum", "12.03.2026", "Kundennummer", "55512"], ["Fällig am", "26.03.2026", "Rechnungsnummer", "RE-4711"]],
        x: [200, 600, 1000, 1400])
    #expect(joined(lines) == [
        "Datum 12.03.2026", "Kundennummer 55512", "Fällig am 26.03.2026", "Rechnungsnummer RE-4711",
    ])
}

@Test func joinsNothingElse() {
    let pages = [
        // The labels were not read, or stand above the values.
        address + [line("55512", x: 1800), line("12.03.2026", x: 1800, y: 160)],
        // A single row.
        [line("Bonn", x: 200), line("12.03.2026", x: 600)],
        // Other left edges.
        [line("Summe", x: 200), line("Steuer", x: 400, y: 160), line("100,00", x: 900), line("19,00", x: 900, y: 160)],
        [line("Summe", x: 200), line("Steuer", x: 200, y: 160), line("100,00", x: 600), line("19,00", x: 700, y: 160)],
        // The address, and a block that was read as one piece or without its labels.
        [line("Frau Erika Mustermann", x: 200), line("Am Markt", x: 200, y: 160),
         line("Kundennummer 55512", x: 800), line("Datum 12.03.2026", x: 800, y: 160)],
        [line("Frau Erika Mustermann", x: 200), line("Am Markt", x: 200, y: 160),
         line("55512", x: 1800), line("12.03.2026", x: 1800, y: 160)],
        // The numbers of articles.
        [line("P100", x: 200), line("P101", x: 200, y: 160), line("17,50", x: 600), line("19,50", x: 600, y: 160)],
        // Far apart on the page.
        [line("Seite", x: 200), line("Blatt", x: 200, y: 3000), line("1", x: 600), line("2", x: 600, y: 3000)],
        // Two columns of running text.
        (0..<4).map { line("und endet mit dem Ablauf des Jahres, sofern der Beitrag", x: 200, y: 100 + Double($0) * 60) }
            + (0..<4).map { line("14 Tage nach dem Zugang dieses Schreibens an den Kunden", x: 1400, y: 100 + Double($0) * 60) },
        // Something stands between them.
        [line("Strom", x: 200), line("kWh", x: 400), line("12,50", x: 600), line("Gas", x: 200, y: 160),
         line("cbm", x: 420, y: 160), line("8,50", x: 600, y: 160)],
    ]
    for lines in pages { #expect(joined(lines) == lines.map(\.text)) }
}
