import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import CoreVideo
import Foundation
import OpenDMSSamples
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// Draws on a white page. The origin is at the top left, like in `WrittenLines`.
private struct Sheet {
    let context: CGContext, size: CGSize

    private func line(_ text: String, _ type: Double, _ font: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .init(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, type, nil),
        ]))
    }
    func width(_ text: String, size type: Double, font: String = "Helvetica") -> Double {
        CTLineGetTypographicBounds(line(text, type, font), nil, nil, nil)
    }
    func write(_ text: String, size type: Double, x: Double, y: Double, font: String = "Helvetica") {
        context.textPosition = CGPoint(x: x, y: size.height - y - type)
        CTLineDraw(line(text, type, font), context)
    }
    /// Ends at `right`, like an amount.
    func write(_ text: String, size type: Double, right: Double, y: Double) {
        write(text, size: type, x: right - width(text, size: type), y: y)
    }
    func fill(_ rect: CGRect, gray: Double = 0) {
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill([CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height)])
        context.setFillColor(CGColor(gray: 0, alpha: 1))
    }
}

private func page(
    _ size: CGSize = CGSize(width: 2480, height: 3508), degrees: Double = 0, _ draw: (Sheet) -> Void
) throws -> CVPixelBuffer {
    try VisionTextRecognizer.drawn(width: Int(size.width), height: Int(size.height)) { context in
        context.translateBy(x: size.width / 2, y: size.height / 2)
        context.rotate(by: degrees * .pi / 180)
        context.translateBy(x: -size.width / 2, y: -size.height / 2)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        draw(Sheet(context: context, size: size))
    }
}

/// Every number is different, so a lost or doubled line is noticed.
private func item(_ number: Int) -> String { "Artikel \(number) kostet \(1000 + number * 37) Euro" }

private func numbers(_ text: String) -> [Int] { text.split(whereSeparator: \.isWhitespace).compactMap { Int($0) } }

// MARK: Small type

private struct Layout: CustomTestStringConvertible {
    var size = CGSize(width: 2480, height: 3508)
    let columns, rows: Int
    let type: Double
    var degrees = 0.0
    var testDescription: String { "\(columns) x \(rows) lines, \(type) pixels, \(degrees) degrees" }
}

/// Such as bank statements, small print and receipts. Vision alone finds 0 to 80 percent.
@Test(.usesVision, arguments: [
    Layout(columns: 1, rows: 110, type: 24), Layout(columns: 3, rows: 80, type: 28),
    Layout(columns: 2, rows: 80, type: 32), Layout(columns: 2, rows: 80, type: 28, degrees: 1.5),
    Layout(size: CGSize(width: 1333, height: 8000), columns: 1, rows: 155, type: 40),
])
private func readsSmallType(layout: Layout) async throws {
    let image = try page(layout.size, degrees: layout.degrees) { sheet in
        for column in 0..<layout.columns {
            for row in 0..<layout.rows {
                sheet.write(
                    item(column * layout.rows + row + 1), size: layout.type,
                    x: 150 + Double(column) * (layout.size.width - 280) / Double(layout.columns),
                    y: 200 + Double(row) * (layout.size.height - 400) / Double(layout.rows))
            }
        }
    }
    let read = try await PageReader().read(image)
    let found = numbers(read.text), lines = layout.columns * layout.rows
    let expected = Set(numbers((1...lines).map(item).joined(separator: "\n")))
    #expect(read.isComplete)
    let recall = Double(expected.intersection(found).count) / Double(expected.count)
    #expect(recall >= 0.9, "recall \(recall)")
    let doubled = Dictionary(grouping: found.filter(expected.contains)) { $0 }.filter { $1.count > 1 }.keys
    #expect(doubled.count <= lines / 50, "\(doubled.sorted())")
}

/// The long lines of a tilted page reach across the edges of the parts.
@Test(.usesVision) func joinsPartsOfATiltedPage() async throws {
    let lines = (1...90).map { row in
        "Posten \(row * 10 + 1000) kostet im Januar \(row * 10 + 2001) Euro und im Februar \(row * 10 + 3002) Euro, "
            + "danach im ganzen Jahr \(row * 10 + 4003) Euro und später noch \(row * 10 + 5004) Euro oder \(row * 10 + 6005) Euro"
    }
    let read = try await PageReader().read(page(degrees: -3) { sheet in
        for (row, line) in lines.enumerated() { sheet.write(line, size: 26, x: 250, y: 300 + Double(row) * 32) }
    })
    let expected = numbers(lines.joined(separator: " ")), found = numbers(read.text)
    #expect(read.isComplete && expected.count == 540)
    #expect(zip(found, expected).count { $0 == $1 } >= 530, "\(found.count) numbers")
}

/// The usual bank statement: what it is on the left, the amount on the right.
@Test(.usesVision, arguments: [0, 1.5])
func keepsTheRowsOfATable(degrees: Double) async throws {
    let image = try page(degrees: degrees) { sheet in
        for row in 1...60 {
            sheet.write("Zahlung \(100 + row)", size: 26, x: 200, y: 300 + Double(row) * 45)
            sheet.write("\(200 + row) Euro", size: 26, x: 2000, y: 300 + Double(row) * 45)
        }
    }
    let lines = try await PageReader().read(image).text.split(separator: "\n").map(String.init)
    let pairs = (1...60).count { row in
        lines.firstIndex(of: "Zahlung \(100 + row)").map { lines.dropFirst($0 + 1).first == "\(200 + row) Euro" } ?? false
    }
    #expect(pairs >= 54)
}

/// At this size, Vision misses only some lines at first. The rest of the table is read again
/// with them, or its rows fall apart.
@Test(.usesVision, arguments: [0, 1.2])
func readsAWholeTableAgain(degrees: Double) async throws {
    let image = try page(degrees: degrees) { sheet in
        for row in 0..<50 {
            let y = 420 + Double(row) * 56
            sheet.write("\(10 + row % 18).02.2026", size: 38, x: 200, y: y)
            sheet.write("Kartenzahlung Supermarkt Ref\(100 + row)", size: 38, x: 520, y: y)
            sheet.write("\(row % 7 + 1).\(200 + row),50", size: 38, right: 2250, y: y)
        }
    }
    let read = try await PageReader().read(image).text
    let rows = (0..<50).count { read.contains("Ref\(100 + $0)\n\($0 % 7 + 1).\(200 + $0),50") }
    #expect(rows >= 48, "\(rows) of 50")
}

/// The points and commas of large amounts look like a broken line.
@Test(.usesVision) func readsALongReceiptInRows() async throws {
    let image = try page(CGSize(width: 2000, height: 8000)) { sheet in
        for row in 0..<79 {
            let y = 100 + Double(row) * 96
            sheet.write("Ref\(100 + row)", size: 71, x: 40, y: y, font: "Menlo")
            let amount = "\(row % 7 + 1).\(200 + row * 7),\(10 + row)"
            sheet.write(amount, size: 71, x: 1960 - sheet.width(amount, size: 71, font: "Menlo"), y: y, font: "Menlo")
        }
    }
    let read = try await PageReader().read(image).text
    let rows = (0..<79).count { read.contains("Ref\(100 + $0)\n\($0 % 7 + 1).\(200 + $0 * 7),\(10 + $0)") }
    #expect(rows >= 75, "\(rows) of 79")
}

private final class Parts: Sendable {
    private let all = Mutex<[CGRect]>([])
    var areas: [CGRect] { all.withLock { $0 } }
    func reader() -> PageReader { PageReader { part in self.all.withLock { $0.append(part) } } }
}

private let letter = (1...30).map { "Dies ist die Zeile \($0) eines ganz gewöhnlichen Briefes." }

@Test(.usesVision) func readsAnOrdinaryPageOnlyOnce() async throws {
    let parts = Parts()
    let image = try page { sheet in
        for (row, line) in letter.enumerated() { sheet.write(line, size: 46, x: 250, y: 300 + Double(row) * 70) }
        sheet.fill(CGRect(x: 250, y: 2600, width: 2000, height: 4))
        sheet.fill(CGRect(x: 1900, y: 100, width: 300, height: 150), gray: 0.5)
    }
    let read = try await parts.reader().read(image)
    #expect(read.isComplete && read.text.contains("Zeile 30"))
    #expect(parts.areas == [CGRect(x: 0, y: 0, width: 2480, height: 3508)])
}

/// The rest of the page stays as it was read at first.
@Test(.usesVision) func readsOnlySmallPrintAgain() async throws {
    let parts = Parts()
    let image = try page { sheet in
        for (row, line) in letter.enumerated() { sheet.write(line, size: 46, x: 250, y: 300 + Double(row) * 70) }
        sheet.write("Musterbank eG, Beispielplatz 5, 12345 Beispielstadt", size: 24, x: 250, y: 3300)
        sheet.write("Amtsgericht Beispielstadt, Vorstand Erika Mustermann", size: 24, x: 250, y: 3335)
    }
    let read = try await parts.reader().read(image)
    #expect(read.isComplete && read.text.contains("Beispielplatz 5") && read.text.contains("Amtsgericht"))
    #expect(read.text.components(separatedBy: "gewöhnlichen").count == 31)
    #expect(parts.areas.count > 1 && parts.areas.dropFirst().allSatisfy { $0.minY > 2400 })
}

private let words = """
    Die Versicherung beginnt mit dem im Vertrag genannten Zeitpunkt und endet mit Ablauf des Jahres sofern der Beitrag \
    rechtzeitig gezahlt wurde und keine andere Vereinbarung getroffen worden ist Der Kunde kann den Vertrag innerhalb von \
    vierzehn Tagen ohne Angabe von Gründen widerrufen Bei Verzug werden Zinsen in gesetzlicher Höhe berechnet und die \
    Leistung ruht bis zur Zahlung Änderungen der Anschrift sind dem Unternehmen unverzüglich in Textform mitzuteilen
    """.split(separator: " ").map(String.init)

/// A full page of prose with normal margins.
private func prose(points: Double, font: String = "Helvetica") throws -> (image: CVPixelBuffer, lines: [String]) {
    let type = points * 300 / 72
    var lines: [String] = [], next = 0
    let image = try page { sheet in
        for row in 0..<Int(2600 / type / 1.25) {
            var line = row % 6 == 0 ? "Am \(10 + row % 20).01.2026 \(row % 7 + 1).\(111 + row * 13),\(10 + row) Euro" : ""
            while sheet.width(line + " " + words[next % words.count], size: type, font: font) < 1950 {
                line += (line.isEmpty ? "" : " ") + words[next % words.count]
                next += 1
            }
            lines.append(line)
            sheet.write(line, size: type, x: 250, y: 400 + Double(row) * type * 1.25, font: font)
        }
    }
    return (image, lines)
}

/// This type is at the limit: Vision reads some of its lines right and garbles others.
@Test(.usesVision, arguments: [(9, "Helvetica"), (9, "Times New Roman"), (9.36, "Times New Roman")])
func leavesNoGarbledLinesInABlock(points: Double, font: String) async throws {
    let (image, lines) = try prose(points: points, font: font)
    let read = try await PageReader().read(image)
    let found = Set(read.text.split(separator: "\n").map(String.init))
    #expect(read.isComplete)
    let right = lines.count { found.contains($0) }
    #expect(right * 10 >= lines.count * 9, "\(right) of \(lines.count)")
}

@Test(.usesVision, arguments: [10, 11, 12], ["Helvetica", "Verdana"])
func readsAFullPageOfNormalTypeOnlyOnce(points: Double, font: String) async throws {
    let parts = Parts()
    let (image, _) = try prose(points: points, font: font)
    #expect(try await parts.reader().read(image).isComplete)
    #expect(parts.areas.count == 1)
}

/// Amounts can be as narrow as a single word.
@Test(.usesVision, arguments: [(32, 1), (32, 2), (36, 1)], [0, 13, 26])
func readsColumnsOfShortAmounts(type: (size: Double, digits: Int), offset: Double) async throws {
    let amounts = (0..<55).map { row in
        "\(type.digits == 1 ? row % 9 + 1 : (row * 7) % 90 + 10),\(10 + (row * 29) % 90)"
    }
    let image = try page { sheet in
        for (row, amount) in amounts.enumerated() {
            let y = 250 + Double(row) * type.size * 1.5
            sheet.write("Artikel Nummer \(1000 + row * 7)", size: type.size, x: 200, y: y)
            sheet.write(amount, size: type.size, right: 2250 + offset, y: y)
        }
    }
    var found = try await PageReader().read(image).text.split(whereSeparator: \.isWhitespace).map(String.init)
    let hits = amounts.count { amount in found.firstIndex(of: amount).map { found.remove(at: $0) } != nil }
    #expect(hits * 10 >= amounts.count * 9, "\(hits) of \(amounts.count)")
}

/// Amounts such as "11,11" are only strokes, but they belong to the others.
@Test(.usesVision) func readsAmountsOfStrokes() async throws {
    let amounts = (0..<65).map { row in "\((row * 7) % 90 + 10),\(String(format: "%02d", (row * 29 + 7) % 100))" }
    let image = try page(CGSize(width: 3024, height: 4032)) { sheet in
        for (row, amount) in amounts.enumerated() {
            let y = 250 + Double(row) * 54
            sheet.write("Artikel Nummer \(1000 + row * 7)", size: 36, x: 1000, y: y)
            sheet.write(amount, size: 36, right: 2126, y: y)
        }
    }
    let found = Set(try await PageReader().read(image).text.split(whereSeparator: \.isWhitespace).map(String.init))
    let hits = amounts.count { found.contains($0) }
    #expect(hits * 10 >= amounts.count * 9, "\(hits) of \(amounts.count)")
}

/// The cells of a row are so close that they look like one line, but Vision returns each of them.
@Test(.usesVision, arguments: [(39, 45), (46, 35), (46, 45), (50, 35)])
func readsTablesWithNarrowGaps(type: Double, gap: Double) async throws {
    let parts = Parts()
    var words: [String] = []
    let image = try page { sheet in
        for row in 0..<40 {
            var x = 200.0
            for cell in ["P\(100 + row)", "Wartung", "\(10 + row % 18).02.2026", "\(row % 9 + 1) Stück", "\(row % 7 + 1).\(211 + row * 9),\(10 + row)", "19 %", "\(row % 6 + 2).\(307 + row * 5),\(50 + row)"] {
                sheet.write(cell, size: type, x: x, y: 250 + Double(row) * type * 1.5)
                x += sheet.width(cell, size: type) + gap
                words += cell.split(separator: " ").map(String.init)
            }
        }
    }
    let read = try await parts.reader().read(image)
    var found = read.text.split(whereSeparator: \.isWhitespace).map(String.init)
    let hits = words.count { word in found.firstIndex(of: word).map { found.remove(at: $0) } != nil }
    #expect(read.isComplete)
    #expect(hits * 100 >= words.count * 97, "\(hits) of \(words.count)")
}

/// Otherwise, nobody can tell which of the two dates is the day of the invoice.
@Test(.usesVision, arguments: [42, 46], [0, 1.2])
func keepsLabelsWithTheirValues(type: Double, degrees: Double) async throws {
    let image = try page(degrees: degrees) { sheet in
        sheet.write("Stadtwerke Beispielstadt GmbH", size: 64, x: 200, y: 180)
        for (row, text) in ["Frau Erika Mustermann", "Musterweg 1", "12345 Beispielstadt"].enumerated() {
            sheet.write(text, size: type, x: 200, y: 480 + Double(row) * type * 1.7)
        }
        for (row, text) in [("Kundennummer", "55512"), ("Rechnungsdatum", "03.02.2026"), ("Fällig am", "17.02.2026")].enumerated() {
            sheet.write(text.0, size: type, x: 1400, y: 480 + Double(row) * type * 1.7)
            sheet.write(text.1, size: type, x: 1900, y: 480 + Double(row) * type * 1.7)
        }
        for row in 0..<8 { sheet.write("Zeile \(row + 1) eines gewöhnlichen Briefes an Sie", size: type, x: 200, y: 1000 + Double(row) * 70) }
    }
    let lines = try await PageReader().read(image).text.split(separator: "\n").map(String.init)
    for line in ["Musterweg 1", "Kundennummer 55512", "Rechnungsdatum 03.02.2026", "Fällig am 17.02.2026"] {
        #expect(lines.contains(line), "\(lines)")
    }
}

/// The general terms beside a letter must not run into its sentences.
@Test(.usesVision) func keepsSmallPrintBesideALetterTogether() async throws {
    let image = try page { sheet in
        for row in 0..<13 { sheet.write("Zeile \(100 + row) des Briefes an Sie", size: 44, x: 200, y: 400 + Double(row) * 75) }
        for row in 0..<30 { sheet.write("Absatz \(200 + row) der allgemeinen Bedingungen", size: 22, x: 1560, y: 400 + Double(row) * 30) }
    }
    let read = try await PageReader().read(image)
    let isLetter = read.text.split(separator: "\n").map { $0.contains("Briefes") }
    #expect(isLetter.count { $0 } == 13 && isLetter.count { !$0 } >= 29)
    #expect(zip(isLetter, isLetter.dropFirst()).count { $0 != $1 } == 1, "\(read.text)")
}

// MARK: What cannot be read

@Test(.usesVision) func saysThatAnEmptyPageIsComplete() async throws {
    let read = try await PageReader().read(page { _ in })
    #expect(read.text.isEmpty && read.isComplete)
}

/// Looks like writing, but has no letters.
private func drawUnreadable(_ sheet: Sheet, lines: Int, x: Double = 300, y: Double = 400, width: Double = 1700) {
    var number: UInt32 = 1
    for line in 0..<lines {
        for x in stride(from: x, to: x + width, by: 7) {
            number = number &* 1_664_525 &+ 1_013_904_223
            let height = Double(number >> 24) / 20 + 5, top = Double(number >> 16 & 255) / 20
            sheet.fill(CGRect(x: x, y: y + Double(line) * 60 + top, width: 4, height: height))
        }
    }
}

@Test(.usesVision, arguments: [1, 2, 20])
func saysThatWritingWasNotRead(lines: Int) async throws {
    let image = try page { drawUnreadable($0, lines: lines) }
    #expect(WrittenLines.find(in: image).count == lines)
    #expect(try await !PageReader().read(image).isComplete)
}

private func drawLetter(_ sheet: Sheet, lines: Int = 13) {
    for row in 0..<lines { sheet.write("Zeile \(100 + row) eines gewöhnlichen Briefes", size: 46, x: 250, y: 300 + Double(row) * 80) }
}

/// Neither two unread lines nor a small share of a page make it unreadable, but a whole block does.
@Test(.usesVision, arguments: [(6, 2, true), (26, 3, true), (13, 10, false)])
func reportsAnUnreadBlock(read: Int, unread: Int, isComplete: Bool) async throws {
    let image = try page { sheet in
        drawLetter(sheet, lines: read)
        drawUnreadable(sheet, lines: unread, y: 2500)
    }
    #expect(try await PageReader().read(image).isComplete == isComplete)
}

/// Reading takes time, so not every speck is worth another look.
@Test(.usesVision) func ignoresDirt() async throws {
    let parts = Parts()
    let image = try page { sheet in
        drawLetter(sheet)
        for row in 0..<4 { drawUnreadable(sheet, lines: 1, x: 400 + Double(row) * 400, y: 1700 + Double(row) * 400, width: 50) }
    }
    #expect(WrittenLines.find(in: image).count { $0.isShort && !$0.isStrokes } >= 4)
    #expect(try await parts.reader().read(image).isComplete)
    #expect(parts.areas.count == 1)
}

/// What else is on letters, and looks a little like writing.
@Test(.usesVision, arguments: ["signature and stamp", "boxes for letters", "comb fields", "picture", "QR code", "checkered paper"])
func givesNoAlarmFor(name: String) async throws {
    var number: UInt32 = 7
    func random(_ range: ClosedRange<Double>) -> Double {
        number = number &* 1_664_525 &+ 1_013_904_223
        return range.lowerBound + Double(number >> 12) / Double(UInt32.max >> 12) * (range.upperBound - range.lowerBound)
    }
    let image = try page { sheet in
        let context = sheet.context
        context.setStrokeColor(CGColor(red: 0.1, green: 0.1, blue: 0.5, alpha: 1))
        context.setLineWidth(7)
        switch name {
        case "signature and stamp":
            var x = 300.0
            context.move(to: CGPoint(x: x, y: 1858))
            while x < 1000 {
                x += random(15...60)
                context.addCurve(
                    to: CGPoint(x: x, y: random(1778...1938)),
                    control1: CGPoint(x: x + random(-40...40), y: random(1778...1938)),
                    control2: CGPoint(x: x + random(-40...40), y: random(1778...1938)))
            }
            context.strokePath()
            for inset in [0.0, 60] { context.strokeEllipse(in: CGRect(x: 1500, y: 1500, width: 420, height: 420).insetBy(dx: inset, dy: inset)) }
            for (index, letter) in "STADTBEISPIELBEHÖRDE".enumerated() {
                context.saveGState()
                context.translateBy(x: 1710, y: 1710)
                context.rotate(by: Double(index) * 0.314)
                context.translateBy(x: 0, y: 160 - sheet.size.height + 40)
                sheet.write(String(letter), size: 40, x: 0, y: 0)
                context.restoreGState()
            }
        case "boxes for letters":
            for row in 0..<12 {
                let y = 1700 + Double(row) * 110
                sheet.write("Name", size: 36, x: 250, y: y)
                for x in stride(from: 600.0, to: 1800, by: 60) {
                    for edge in [0.0, 55] { sheet.fill(CGRect(x: x, y: y - 10 + edge, width: 53, height: 3)) }
                    for edge in [0.0, 50] { sheet.fill(CGRect(x: x + edge, y: y - 10, width: 3, height: 55)) }
                }
            }
        case "comb fields":
            for row in 0..<6 {
                let y = 2300 + Double(row) * 140
                sheet.fill(CGRect(x: 250, y: y + 60, width: 1600, height: 3))
                for x in stride(from: 250.0, to: 1870, by: 58) { sheet.fill(CGRect(x: x, y: y + 35, width: 3, height: 25)) }
            }
        case "picture":
            for _ in 0..<20_000 {
                sheet.fill(
                    CGRect(x: random(250...2100), y: random(1500...2700), width: random(4...40), height: random(4...40)),
                    gray: random(0...1))
            }
        case "QR code":
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(String(repeating: "abcdef0123456789", count: 12).utf8)
            context.interpolationQuality = .none
            if let code = filter.outputImage.flatMap({ CIContext().createCGImage($0, from: $0.extent) }) {
                context.draw(code, in: CGRect(x: 500, y: 300, width: 1400, height: 1400))
            }
        default:
            for y in stride(from: 30.0, to: 3500, by: 59) { sheet.fill(CGRect(x: 0, y: y, width: 2480, height: 3), gray: 0.55) }
            for x in stride(from: 30.0, to: 2480, by: 59) { sheet.fill(CGRect(x: x, y: 0, width: 3, height: 3508), gray: 0.55) }
        }
        drawLetter(sheet)
    }
    let read = try await PageReader().read(image)
    #expect(read.isComplete)
    #expect(read.text.split(separator: "\n").count { $0.contains("gewöhnlichen") } >= 12)
}

// MARK: Written lines

@Test func findsEveryLine() throws {
    for degrees in [0, 1.5, -3] {
        let lines = try WrittenLines.find(in: page(degrees: degrees) { sheet in
            for row in 0..<40 { sheet.write("Dies ist die Zeile mit der Nummer \(row)", size: 24, x: 300, y: 300 + Double(row) * 30) }
            sheet.write("und rechts eine andere Spalte", size: 46, x: 1500, y: 300)
        })
        #expect(lines.count == 41, "\(degrees) degrees")
        #expect(lines.count { $0.bounds.minX > 1000 && $0.height > 30 } == 1)
        #expect(lines.allSatisfy { $0.bounds.minX > 1000 || $0.height < 26 })
    }
}

/// Two columns far apart. A wrong tilt can bring each row to the height of the next one.
@Test(arguments: [-3, -1, 0, 1.5, 4])
func measuresTheTilt(degrees: Double) throws {
    let lines = try WrittenLines.find(in: page(degrees: degrees) { sheet in
        for row in 1...40 {
            sheet.write("Zahlung \(100 + row)", size: 26, x: 200, y: 400 + Double(row) * 45)
            sheet.write("\(200 + row) Euro", size: 26, x: 2000, y: 400 + Double(row) * 45)
        }
    })
    // Turned to the left is upwards.
    #expect(abs(WrittenLines.slope(of: lines) + tan(degrees * .pi / 180)) < 0.002, "\(WrittenLines.slope(of: lines))")
}

@Test func findsNoLinesInOtherThings() throws {
    let image = try page { sheet in
        // A table without text, a picture and a bar code.
        for y in stride(from: 300.0, to: 900, by: 60) { sheet.fill(CGRect(x: 200, y: y, width: 2000, height: 4)) }
        for x in stride(from: 200.0, to: 2200, by: 400) { sheet.fill(CGRect(x: x, y: 300, width: 4, height: 540)) }
        sheet.fill(CGRect(x: 200, y: 1200, width: 800, height: 600), gray: 0.4)
        for x in stride(from: 1200.0, to: 1900, by: 11) { sheet.fill(CGRect(x: x, y: 1200, width: 5, height: 160)) }
    }
    #expect(WrittenLines.find(in: image).isEmpty)
}
