import Foundation
import OpenDMSCore
import Testing

extension DocumentMetadata {
    fileprivate static func fixture(date: String? = nil, sender: String? = nil, title: String = "") -> Self {
        DocumentMetadata(
            documentType: "Rechnung", sender: sender, date: date.flatMap(CalendarDate.init(iso:)),
            referenceYear: nil, title: title, tags: [])
    }
}

/// What every generated name must be, whatever the model answered.
private func expectSafe(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let forbidden = name.unicodeScalars.filter {
        $0 == "/" || $0 == ":" || [.control, .unassigned].contains($0.properties.generalCategory)
    }
    #expect(forbidden.isEmpty, sourceLocation: sourceLocation)
    #expect(!name.isEmpty && !name.hasPrefix("."), sourceLocation: sourceLocation)
    #expect(name.count <= 120, sourceLocation: sourceLocation)
    // File URLs decompose names, so this is the longest form in use.
    #expect(name.decomposedStringWithCanonicalMapping.utf8.count <= 255, sourceLocation: sourceLocation)
    #expect(isComposed(name), sourceLocation: sourceLocation)
}

/// `==` treats composed and decomposed text as equal, so the scalars are compared.
private func isComposed(_ text: String) -> Bool {
    Array(text.unicodeScalars) == Array(text.precomposedStringWithCanonicalMapping.unicodeScalars)
}

/// U+FDD0. Swift does not accept it in a literal.
private let nonCharacter = String(Unicode.Scalar(UInt32(0xFDD0))!)

// MARK: Building

@Test func buildsDesignExample() {
    #expect(FileNamer.name(for: .fixture(date: "2026-03-14", sender: "Allianz", title: "Beitragsrechnung Hausrat"), originalName: "Scan 1.PDF")
            == "2026-03-14 Allianz – Beitragsrechnung Hausrat.PDF")
}

@Test func leavesOutMissingParts() {
    func name(_ metadata: DocumentMetadata) -> String { FileNamer.name(for: metadata, originalName: "Scan 1.pdf") }
    #expect(name(.fixture(date: "2026-03-14", title: "Titel")) == "2026-03-14 Titel.pdf")
    #expect(name(.fixture(sender: "Allianz", title: "Titel")) == "Allianz – Titel.pdf")
    #expect(name(.fixture(date: "2026-03-14", sender: "Allianz")) == "2026-03-14 Allianz.pdf")
    #expect(name(.fixture(title: "Titel")) == "Titel.pdf")
    #expect(name(.fixture(date: "2026-03-14", sender: " . ", title: "\n")) == "2026-03-14.pdf")
}

@Test(arguments: ["Scan 1.pdf", "Scan  1.PDF", "Foto\u{202F}2.heic", "Ohne Endung", "Nr. 5"])
func keepsTheOriginalNameWithoutUsableParts(original: String) {
    #expect(FileNamer.name(for: .fixture(sender: "..", title: " \u{0} "), originalName: original) == original)
}

@Test(arguments: [
    ("a/b:c.pdf", "a-b-c.pdf"), ("..pdf", "Document.pdf"), (".pdf", "pdf"), ("", "Document"), ("..", "Document"),
    ("/", "-"), ("a\nb.pdf", "a b.pdf"),
    ("a\u{378}b.pdf", "ab.pdf"), ("\u{FFFF}", "Document"), ("a.p\u{10FFFF}df", "a.pdf"),
])
func makesAnUnsafeOriginalNameSafe(original: String, expected: String) {
    #expect(FileNamer.name(for: .fixture(), originalName: original) == expected)
}

@Test(arguments: [
    ("Scan", ""), ("Scan.pdf", ".pdf"), ("a.b.JPEG", ".JPEG"), ("Rechnung 1.2", ""), ("Nr. 5a", ""),
    (".pdf", ""), ("x.a/b", ""), ("x.\(String(repeating: "a", count: 300))", ""),
])
func takesOnlyARealExtension(original: String, expected: String) {
    #expect(FileNamer.name(for: .fixture(title: "Titel"), originalName: original) == "Titel" + expected)
}

@Test(arguments: [
    ("Rechnung.pdf", "Scan.pdf", "Rechnung.pdf"), ("Rechnung.PDF", "Scan.pdf", "Rechnung.pdf"), ("Rechnung.pdf", "Scan.PDF", "Rechnung.PDF"),
    ("Rechnung.pdf\u{200B} ", "Scan.pdf", "Rechnung.pdf"), ("Rechnung .pdf", "Scan.pdf", "Rechnung.pdf"),
    ("Rechnung.pdf.pdf", "Scan.pdf", "Rechnung.pdf"), ("Rechnung.PDF .pdf", "Scan.pdf", "Rechnung.pdf"),
    ("Rechnung.pdf.jpeg", "Foto.jpeg", "Rechnung.pdf.jpeg"),
    // Only the extension: there is no title.
    (".pdf.pdf", "Scan 1.pdf", "Scan 1.pdf"),
    (".pdf", "Scan 1.pdf", "Scan 1.pdf"), (" .PDF ", "Scan 1.pdf", "Scan 1.pdf"),
    // Something else that belongs to the title.
    ("Rechnung.pdf", "Foto.jpeg", "Rechnung.pdf.jpeg"), ("Rechnung.pdf", "Ohne Endung", "Rechnung.pdf"),
    ("pdf", "Scan.pdf", "pdf.pdf"), ("Rechnungpdf", "Scan.pdf", "Rechnungpdf.pdf"), ("Rechnung.pdf Kopie", "Scan.pdf", "Rechnung.pdf Kopie.pdf"),
])
func doesNotRepeatTheExtension(title: String, original: String, expected: String) {
    #expect(FileNamer.name(for: .fixture(title: title), originalName: original) == expected)
}

@Test func leavesOutATitleThatIsOnlyTheExtension() {
    #expect(FileNamer.name(for: .fixture(date: "2026-03-14", sender: "Allianz", title: ".pdf"), originalName: "Scan.pdf")
            == "2026-03-14 Allianz.pdf")
}

// MARK: Sanitizing

@Test(arguments: [("A/B: C", "A-B- C"), ("..versteckt", "versteckt"), ("a\u{0}\nb", "a b"), ("  x  ", "x")])
func sanitizes(_ input: String, _ expected: String) { #expect(FileNamer.sanitize(input) == expected) }

@Test(arguments: [
    ("", ""), (" . .. ", ""), (". .x", "x"), ("../../etc", "-..-etc"),
    ("a\u{A0}\t\u{2028}b", "a b"),
    // A slash with a combining mark is not equal to "/" as a character.
    ("a/\u{301}b", "a-\u{301}b"), ("\u{301}x", "x"), (".\u{301}x", "x"),
    // Invisible characters: right-to-left override, soft hyphen, zero-width space, joiner.
    ("a\u{202E}fdp", "afdp"), ("Bei\u{AD}trag", "Beitrag"), ("e\u{200B}\u{301}", "\u{E9}"), ("\u{200D}", ""),
    // Not assigned to any character, which the file system refuses.
    ("\u{378}a\(nonCharacter)b\u{FFFF}\u{10FFFF}", "ab"), ("\u{FFFE} \u{378}", ""), ("e\u{378}\u{301}", "\u{E9}"),
    ("👨‍👩‍👧 Familie", "👨‍👩‍👧 Familie"),
    ("Müller & Söhne GmbH, Köln (100 %)", "Müller & Söhne GmbH, Köln (100 %)"),
])
func sanitizesHostileText(_ input: String, _ expected: String) {
    let result = FileNamer.sanitize(input)
    #expect(Array(result.unicodeScalars) == Array(expected.unicodeScalars))
    #expect(FileNamer.sanitize(result) == result)
}

@Test func composesNames() {
    let name = FileNamer.name(
        for: .fixture(sender: "Beho\u{308}rde", title: "Gebu\u{308}hr"), originalName: "Scan.pdf")
    #expect(Array(name.unicodeScalars) == Array("Beh\u{F6}rde – Geb\u{FC}hr.pdf".unicodeScalars))
    #expect(isComposed(FileNamer.name(for: .fixture(), originalName: "Beho\u{308}rde.pdf")))
    #expect(isComposed(FileNamer.withSuffix("Beho\u{308}rde.pdf", 2)))
}

// MARK: Length

@Test func cutsALongTitleAtAWordBoundary() {
    let title = String(repeating: "Beitragsrechnung ", count: 18)
    let name = FileNamer.name(for: .fixture(date: "2026-03-14", sender: "Allianz", title: title), originalName: "Scan.pdf")
    expectSafe(name)
    // 109 characters. A sixth word would make it 126.
    #expect(name == "2026-03-14 Allianz – " + Array(repeating: "Beitragsrechnung", count: 5).joined(separator: " ") + ".pdf")
}

@Test func usesAllCharactersIfTheyFit() {
    // 11 + 7 + 3 + 95 + 4 = 120
    let title = String(repeating: "x", count: 95)
    let exact = FileNamer.name(for: .fixture(date: "2026-03-14", sender: "Allianz", title: title), originalName: "Scan.pdf")
    #expect(exact == "2026-03-14 Allianz – \(title).pdf")
    // One word without any boundary is cut in the middle.
    let cut = FileNamer.name(for: .fixture(date: "2026-03-14", sender: "Allianz", title: title + "yy"), originalName: "Scan.pdf")
    #expect(cut == exact)
}

@Test func doesNotGiveUpALongWordForADistantBoundary() {
    let name = FileNamer.name(for: .fixture(title: "A " + String(repeating: "x", count: 300)), originalName: "Scan.pdf")
    #expect(name == "A " + String(repeating: "x", count: 114) + ".pdf")
}

@Test func leavesNoSeparatorAtTheCut() {
    let title = String(repeating: "x", count: 110) + " – " + String(repeating: "y", count: 20)
    #expect(FileNamer.name(for: .fixture(title: title), originalName: "Scan.pdf") == String(repeating: "x", count: 110) + ".pdf")
}

@Test func cutsASenderThatLeavesNoRoomForTheTitle() {
    let metadata = DocumentMetadata.fixture(
        date: "2026-03-14", sender: String(repeating: "Amt ", count: 100), title: "Bescheid")
    let name = FileNamer.name(for: metadata, originalName: "Scan.pdf")
    expectSafe(name)
    #expect(name.hasPrefix("2026-03-14 Amt Amt"))
    #expect(name.hasSuffix("Amt – Bescheid.pdf"))
    #expect(name.count > 110)
}

private let family = "👨‍👩‍👧‍👦"
/// One character that is longer than any file name.
private let tower = "a" + String(repeating: "\u{301}", count: 400)

@Test(arguments: [
    String(repeating: family, count: 60), String(repeating: "ä", count: 300), String(repeating: "ǖ", count: 300),
    String(repeating: "한", count: 300), String(repeating: "🇩🇪", count: 300), String(repeating: "e\u{301}", count: 300),
    String(repeating: "/", count: 300), String(repeating: "../", count: 300), String(repeating: "x ", count: 5000),
    tower, String(repeating: "\u{0}", count: 300), String(repeating: "x\u{378}\(nonCharacter)\u{FFFF}\u{10FFFF}", count: 90), "–", " – ", "",
])
func isAlwaysASafeName(text: String) throws {
    for metadata in [
        DocumentMetadata.fixture(date: "2026-03-14", sender: text, title: text), .fixture(sender: text, title: text),
        .fixture(date: "2026-03-14", sender: text, title: "Titel"), .fixture(date: "2026-03-14", sender: "Allianz", title: text),
        .fixture(title: text), .fixture(sender: text),
    ] {
        for original in ["Scan.pdf", "Scan", text, text + ".pdf"] {
            let name = FileNamer.name(for: metadata, originalName: original)
            expectSafe(name)
            #expect(FileNamer.withSuffix(name, 1) == name)
            for number in [2, 10, 999] {
                let suffixed = FileNamer.withSuffix(name, number)
                expectSafe(suffixed)
                #expect(suffixed.contains(" (\(number))"))
            }
        }
    }
}

@Test func cutsOnlyBetweenWholeCharacters() {
    let name = FileNamer.name(for: .fixture(title: String(repeating: family, count: 60)), originalName: "Scan.pdf")
    let base = name.dropLast(4)
    #expect(!base.isEmpty && base.allSatisfy { String($0) == family })
}

// MARK: Suffix

@Test func addsASuffixBeforeTheExtension() {
    #expect(FileNamer.withSuffix("a.pdf", 1) == "a.pdf")
    #expect(FileNamer.withSuffix("a.pdf", 2) == "a (2).pdf")
    #expect(FileNamer.withSuffix("a", 3) == "a (3)")
    #expect(FileNamer.withSuffix("Nr. 5", 2) == "Nr. 5 (2)")
}

@Test func keepsTheLimitWithASuffix() {
    let name = String(repeating: "x", count: 116) + ".pdf"
    #expect(FileNamer.withSuffix(name, 2) == String(repeating: "x", count: 112) + " (2).pdf")
    #expect(FileNamer.withSuffix(name, 10) == String(repeating: "x", count: 111) + " (10).pdf")
}

// MARK: Parsing

@Test(arguments: [
    ("Allianz", "Beitragsrechnung Hausrat"), ("Stadt Köln", "Bescheid 2025"), ("A-B GmbH", "Strom-Abschlag 3.1"),
    ("Finanzamt", "Steuerbescheid (2024)"), ("Bank", "Auszug (1)"), ("Dr. Müller", "Rechnung – Labor – Teil 2"),
])
func parsesWhatItBuilt(sender: String, title: String) throws {
    let metadata = DocumentMetadata.fixture(date: "2026-03-14", sender: sender, title: title)
    let name = FileNamer.name(for: metadata, originalName: "Scan 1.pdf")
    let decomposed = name.decomposedStringWithCanonicalMapping
    for name in [name, FileNamer.withSuffix(name, 2), FileNamer.withSuffix(name, 999), decomposed] {
        let parsed = try #require(FileNamer.parse(name))
        #expect(parsed.date == metadata.date)
        #expect(parsed.sender == sender)
        #expect(parsed.title == title)
        #expect(isComposed(parsed.sender) && isComposed(parsed.title))
    }
}

/// The rules for names that can be read in more than one way.
@Test(arguments: [
    // Without a separator there is no sender, only a title.
    ("2026-03-14 Titel.pdf", "", "Titel"), ("2026-03-14.pdf", "", ""), ("2026-03-14 (2).pdf", "", ""),
    // The first separator counts. Titles contain dashes more often than senders do.
    ("2026-03-14 A – B – C.pdf", "A", "B – C"),
    // A number from 2 to 999 in brackets at the end is a suffix, even if it was part of the title.
    ("2026-03-14 A – Teil (2).pdf", "A", "Teil"), ("2026-03-14 A – Teil (02).pdf", "A", "Teil (02)"),
    ("2026-03-14 A – Teil (2) (3).pdf", "A", "Teil (2)"),
])
func decidesAmbiguousNames(name: String, sender: String, title: String) throws {
    let parsed = try #require(FileNamer.parse(name))
    #expect(parsed.date.iso == "2026-03-14")
    #expect(parsed.sender == sender)
    #expect(parsed.title == title)
}

@Test(arguments: [
    "Scan 1.pdf", "", ".pdf", "Allianz – Titel.pdf", "2026-02-30 Allianz – Titel.pdf", "2026-03-14Allianz.pdf",
    "2026-03-14_Scan.pdf", "14.03.2026 Allianz – Titel.pdf",
])
func rejectsOtherNames(name: String) { #expect(FileNamer.parse(name) == nil) }
