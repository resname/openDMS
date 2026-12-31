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

// The 2B model did this in planning.
@Test(arguments: ["14.03.2026", "14.3.2026", " 2026-03-14 "])
func acceptsGermanDateFromModel(date: String) throws {
    #expect(try parse(.fixture(date: date)).metadata.date?.iso == "2026-03-14")
}

@Test(arguments: ["30.02.2026", "14.03.26", "März 2026", "2026", "14.03.2026.", "0206-03-14", "14.03.2101"])
func ignoresUnusableDates(date: String) throws {
    #expect(try parse(.fixture(date: date)).metadata.date == nil)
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
