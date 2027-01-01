import CoreGraphics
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

    func write(_ text: String, size type: Double, x: Double, y: Double) {
        let font = CTFontCreateWithName("Helvetica" as CFString, type, nil)
        context.textPosition = CGPoint(x: x, y: size.height - y - type)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [.init(kCTFontAttributeName as String): font])), context)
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

// MARK: What cannot be read

@Test(.usesVision) func saysThatAnEmptyPageIsComplete() async throws {
    let read = try await PageReader().read(page { _ in })
    #expect(read.text.isEmpty && read.isComplete)
}

/// Looks like writing, but has no letters.
@Test(.usesVision, arguments: [1, 2, 20])
func saysThatWritingWasNotRead(lines: Int) async throws {
    let image = try page { sheet in
        for line in 0..<lines {
            for x in stride(from: 300.0, to: 2000, by: 9) {
                let height = 6 + (x * 7).truncatingRemainder(dividingBy: 11)
                sheet.fill(CGRect(x: x, y: 400 + Double(line) * 60, width: 4, height: height + 8))
            }
        }
    }
    let written = WrittenLines.find(in: image)
    #expect(written.count == lines)
    #expect(try await !PageReader().read(image).isComplete)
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
