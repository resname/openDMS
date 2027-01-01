import OpenDMSCore
import Testing

extension ClassificationAnswer {
    static func fixture(
        documentType: String = "Rechnung", sender: String = "Muster GmbH", date: String = "2026-03-14",
        referenceYear: String = "2026", title: String = "Inspektion", tags: [String] = [],
        folder: String = "Auto", suggestedFolder: String = ""
    ) -> ClassificationAnswer {
        ClassificationAnswer(
            documentType: documentType, sender: sender, date: date, referenceYear: referenceYear,
            title: title, tags: tags, folder: folder, suggestedFolder: suggestedFolder)
    }
}

private func parse(_ answer: ClassificationAnswer, folderNames: [String] = ["Auto"]) throws -> Suggestion {
    try AnswerParser.parse(answer, folderNames: folderNames)
}

@Test func takesOverACompleteAnswer() throws {
    let s = try parse(.fixture(tags: ["Auto", "Werkstatt"]))
    #expect(s == Suggestion(
        metadata: DocumentMetadata(
            documentType: "Rechnung", sender: "Muster GmbH", date: CalendarDate(iso: "2026-03-14"),
            referenceYear: 2026, title: "Inspektion", tags: ["Auto", "Werkstatt"]),
        folderName: "Auto", suggestedFolder: nil))
}

@Test func parsesEmptyFieldsAsMissing() throws {
    let s = try parse(.fixture(sender: " ", date: "", referenceYear: "", folder: "NONE", suggestedFolder: "Verein"))
    #expect(s.metadata.sender == nil && s.metadata.date == nil && s.metadata.referenceYear == nil)
    #expect(s.folderName == nil && s.suggestedFolder == "Verein")
}

@Test(arguments: ["Geheim", "", "  ", "auto", "none"])
func rejectsUnknownFolder(folder: String) {
    #expect(throws: ClassifierError.invalidAnswer) { try parse(.fixture(folder: folder)) }
}

@Test func dropsTheSuggestedFolderWhenAFolderWasChosen() throws {
    #expect(try parse(.fixture(suggestedFolder: "Verein")).suggestedFolder == nil)
}

// Small models write dates as they stand in the document.
@Test(arguments: [
    "14.03.2026", "14.3.2026", " 2026-03-14 ", "14-03-2026", "14/3/2026", "2026-3-14", "2026/03/14", "2026.03.14", "14. 03. 2026",
    "14. März 2026", "14 Mar 2026", "March 14, 2026", "14.03.2026.", "20260314", "2026-03-14T10:00:00",
])
func acceptsEveryClearDateFromTheModel(date: String) throws {
    #expect(try parse(.fixture(date: date)).metadata.date?.iso == "2026-03-14")
}

@Test(arguments: ["30.02.2026", "14.03.26", "März 2026", "2026", "0206-03-14", "14.03.2026 15.03.2026", "2026-14-03", "14-03-26", "4711 14.03.2026", "14.03.2101"])
func ignoresUnusableDates(date: String) throws {
    #expect(try parse(.fixture(date: date)).metadata.date == nil)
}

/// The sender becomes part of the file name.
@Test(arguments: [
    ("Muster GmbH, Musterweg 5, 00123 Musterstadt", "Muster GmbH"), ("Muster GmbH, 00123 Musterstadt", "Muster GmbH"),
    ("Muster GmbH, Inhaber A. Muster, Musterweg 5", "Muster GmbH, Inhaber A. Muster"),
    ("Stadt Muster, Ordnungsamt", "Stadt Muster, Ordnungsamt"), ("Studio 54", "Studio 54"), ("1. FC Muster", "1. FC Muster"),
    ("Muster GmbH,", "Muster GmbH"),
])
func removesTheAddressFromTheSender(answer: String, sender: String) throws {
    #expect(try parse(.fixture(sender: answer)).metadata.sender == sender)
}

@Test(arguments: ["N/A", "n/a", "None", "unbekannt", "Unknown", "keiner", "-", "(kein Absender)", "not specified", "NONE"])
func readsAWordForNothingAsMissing(answer: String) throws {
    #expect(try parse(.fixture(sender: answer)).metadata.sender == nil)
}

/// A German document has the day first, an English one can be American.
@Test func readsAmbiguousDatesOnlyInTheGermanWay() throws {
    #expect(try parse(.fixture(date: "03.04.2026")).metadata.date?.iso == "2026-04-03")
    #expect(try parse(.fixture(date: "03-04-2026")).metadata.date?.iso == "2026-04-03")
    #expect(try parse(.fixture(date: "03/04/2026")).metadata.date == nil)
    #expect(try parse(.fixture(date: "03/14/2026")).metadata.date == nil)
    #expect(try parse(.fixture(date: "03/03/2026")).metadata.date?.iso == "2026-03-03")
}

@Test(arguments: [("1899", nil), ("1900", 1900), ("2100", 2100), ("2101", nil), ("2025/26", nil), (" 2025 ", 2025)])
func keepsOnlyPlausibleYears(text: String, year: Int?) throws {
    #expect(try parse(.fixture(referenceYear: text)).metadata.referenceYear == year)
}

@Test func joinsLineBreaksAndRepeatedSpaces() throws {
    let s = try parse(.fixture(
        documentType: " Rechnung\n", sender: "Muster\r\nVersicherung   AG ", title: "Beitrag\n\n Hausrat",
        folder: "NONE", suggestedFolder: " Mein\nVerein "))
    #expect(s.metadata.documentType == "Rechnung")
    #expect(s.metadata.sender == "Muster Versicherung AG")
    #expect(s.metadata.title == "Beitrag Hausrat")
    #expect(s.suggestedFolder == "Mein Verein")
}

@Test func keepsAtMostThreeNonEmptyTags() throws {
    let s = try parse(.fixture(tags: [" ", "a", "b\nc", "", "d", "e"]))
    #expect(s.metadata.tags == ["a", "b c", "d"])
}

@Test(arguments: [
    ("Beho\u{308}rden", "Beh\u{F6}rden"),
    ("Beh\u{F6}rden", "Beho\u{308}rden"),
])
func returnsTheConfiguredFolderNameWhateverItsUnicodeForm(configured: String, answered: String) throws {
    let name = try #require(try parse(.fixture(folder: answered), folderNames: ["Auto", configured]).folderName)
    #expect(Array(name.unicodeScalars) == Array(configured.unicodeScalars))
}

/// A folder from Finder can have spaces at its ends or a line break in its name. The model sees it
/// trimmed and on one line.
@Test(arguments: ["Mein  Auto\n", " Mein Auto", "Mein\nAuto"], ["Mein Auto", " Mein\nAuto "])
func findsAFolderWithAnUntidyName(configured: String, answered: String) throws {
    #expect(try parse(.fixture(folder: answered), folderNames: ["Bank", configured]).folderName == configured)
}

/// Nobody knows which one the model means, so the user decides.
@Test func choosesNoFolderIfTwoLookTheSame() throws {
    #expect(try parse(.fixture(folder: "Auto"), folderNames: ["Auto", "Auto "]).folderName == nil)
    #expect(try parse(.fixture(folder: "Auto"), folderNames: ["Auto", "Auto"]).folderName == "Auto")
    #expect(try parse(.fixture(folder: "NONE"), folderNames: ["NONE"]).folderName == nil)
}
