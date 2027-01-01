import Foundation
import OpenDMSCore
import OpenDMSSamples
import Testing

private let letter = "Musterhaus Versicherung AG, Köln, 14. März 2026, Beitragsrechnung für 2025 zu Ihrem Vertrag"
private let insurance = folder("Versicherungen")
private let taxes = folder("Steuern", subfolderPerYear: true)

private func folder(_ path: String, subfolderPerYear: Bool = false) -> Folder {
    Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: subfolderPerYear, isActive: true)
}

private func day(_ iso: String) -> CalendarDate { CalendarDate(iso: iso)! }

/// Without other arguments, a document that is safe to file.
private func input(
    sender: String? = "Musterhaus Versicherung AG", date: CalendarDate? = day("2026-03-14"), referenceYear: Int? = 2025,
    folder: Folder? = insurance, text: String = letter, today: CalendarDate = day("2026-12-31"),
    earlier: [FolderID] = [], similar: [FolderID] = [], duplicateOf: DocumentID? = nil, hasConflict: Bool = false
) -> CheckInput {
    let metadata = DocumentMetadata(
        documentType: "Rechnung", sender: sender, date: date, referenceYear: referenceYear, title: "Titel", tags: [])
    return CheckInput(
        suggestion: Suggestion(metadata: metadata, folderName: folder?.path, suggestedFolder: nil),
        folder: folder, text: text, today: today,
        sameSenderAndType: EarlierFilings(confirming: earlier, possible: earlier + similar), duplicateOf: duplicateOf, hasConflict: hasConflict)
}

private func reasons(_ input: CheckInput) -> [ReviewReason] { DocumentChecker().reasons(for: input) }

@Test func filesADocumentWithoutProblems() {
    #expect(reasons(input()) == [])
    #expect(reasons(input(folder: taxes)) == [])
}

@Test func reportsThatNoFolderFits() {
    // Without a folder nobody knows whether it needs a year.
    #expect(reasons(input(referenceYear: nil, folder: nil)) == [.noFolderFits])
}

@Test func needsFortyLettersOrDigits() {
    let start = "Allianz 14.03.2026 "  // 15 letters and digits
    func result(_ count: Int) -> [ReviewReason] {
        reasons(input(sender: "Allianz", text: start + String(repeating: "ä ", count: count - 15) + "... --- !!!"))
    }
    #expect(result(39) == [.tooLittleText])
    #expect(result(40) == [])
}

@Test func checksTheDate() {
    #expect(reasons(input(date: nil)) == [.dateMissing])
    #expect(reasons(input(date: day("2026-03-15"))) == [.dateNotInText])
    #expect(reasons(input(today: day("2026-03-13"))) == [.dateInFuture])
    #expect(reasons(input(date: day("2027-03-14"))) == [.dateInFuture, .dateNotInText])
}

@Test func reportsDoubtsAboutTheDateAndTheYear() {
    let text = "Musterhaus Versicherung AG, Unterlagen\nKöln, 14.03.2026\nUnser Gespräch am 01.02.2026\nBescheid für 2025"
    #expect(reasons(input(folder: taxes, text: text)) == [])
    #expect(reasons(input(date: day("2026-02-01"), referenceYear: 2026, text: text)) == [.dateDoubtful])
    #expect(reasons(input(referenceYear: 2026, folder: taxes, text: text)) == [.yearDoubtful])
    // One reason for each field is enough.
    #expect(reasons(input(date: day("2026-02-01"), text: text, today: day("2026-01-01"))) == [.dateInFuture])
}

@Test(arguments: ["2026-03-14T00:01:00+01:00", "2026-03-14T23:59:00+01:00"])
func aDocumentFromTodayIsNotInTheFuture(now: String) throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
    let parts = calendar.dateComponents([.year, .month, .day], from: try Date(now, strategy: .iso8601))
    let today = try #require(CalendarDate(year: parts.year!, month: parts.month!, day: parts.day!))
    #expect(reasons(input(today: today)) == [])
    #expect(reasons(input(date: day("2026-03-15"), text: letter + " 15.03.2026", today: today)) == [.dateInFuture])
}

@Test func checksTheSender() {
    #expect(reasons(input(sender: nil)) == [.senderMissing])
    #expect(reasons(input(sender: " - ")) == [.senderMissing])
    #expect(reasons(input(sender: "Nordlicht Versicherung AG")) == [.senderNotInText])
}

@Test(arguments: [
    "Personalabteilung", "Apotheke", "Der Bürgermeister", "Freie Tankstelle", "Head of People", "Die Geschäftsführung", "Der Markt", "HR-Department",
    "Abteilung Buchhaltung", "Praxis", "KUNDENSERVICE",
])
func doubtsASenderWithoutAName(sender: String) {
    #expect(reasons(input(sender: sender, text: letter + "\n" + sender)) == [.senderDoubtful])
}

@Test(arguments: ["Finanzamt", "Finanzamt Bonn", "Muster Apotheke", "Markt-Apotheke", "Stadt-Sparkasse", "Markt Apotheke", "Praxis Dr. Muster", "Stadt Köln", "Birnbaum", "Deutsche Bank", "Bau + Garten Müller"])
func trustsASenderWithAName(sender: String) {
    #expect(reasons(input(sender: sender, text: letter + "\n" + sender)) == [])
}

@Test(arguments: [
    ("Landesverwaltungsamt", "Bundesverwaltungsamt"), ("Landeskriminalamt", "Bundeskriminalamt"),
    ("Landesversicherungsanstalt", "Bundesversicherungsanstalt"),
])
func tellsStateAndFederalOfficesApart(state: String, federal: String) {
    #expect(reasons(input(sender: state, text: letter + "\n" + federal)) == [.senderNotInText])
    #expect(reasons(input(sender: federal, text: letter + "\n" + federal)) == [])
}

@Test func tellsABankFromAnEngineer() {
    #expect(reasons(input(sender: "ING", text: letter + "\nDipl.-Ing. Muster")) == [.senderNotInText])
    #expect(reasons(input(sender: "ING Bank", text: letter + "\nDipl.-Ing. Bank")) == [.senderNotInText])
    #expect(reasons(input(sender: "ING", text: letter + "\nING")) == [])
}

@Test func checksTheYearOnlyIfTheFolderNeedsIt() {
    #expect(reasons(input(referenceYear: nil, folder: taxes)) == [.yearMissing])
    #expect(reasons(input(referenceYear: 2024, folder: taxes)) == [.yearNotInText])
    #expect(reasons(input(referenceYear: nil)) == [])
    #expect(reasons(input(referenceYear: 2024)) == [])
}

@Test func comparesWithEarlierFilings() {
    let a = FolderID(), b = FolderID()
    #expect(reasons(input(earlier: [a])) == [])
    #expect(reasons(input(earlier: [a, a])) == [.contradictsPastFiling(usualFolder: a)])
    #expect(reasons(input(earlier: [a, b, b])) == [.contradictsPastFiling(usualFolder: b)])
    #expect(reasons(input(earlier: [a, insurance.id])) == [])
    // Also if the sender was read a little differently.
    #expect(reasons(input(similar: [a, a])) == [.contradictsPastFiling(usualFolder: a)])
    #expect(reasons(input(earlier: [a, a], similar: [insurance.id])) == [])
    #expect(reasons(input(earlier: [a, a, a, insurance.id])) == [])
    #expect(reasons(input(earlier: [insurance.id, insurance.id])) == [])
}

/// Equally common folders must not lead to a different answer in every run.
@Test func namesTheFirstOfEquallyCommonFolders() {
    for _ in 1...20 {
        let folders = (1...5).map { _ in FolderID() }
        #expect(reasons(input(earlier: folders)) == [.contradictsPastFiling(usualFolder: folders[0])])
    }
}

@Test func reportsDuplicatesAndConflicts() {
    let other = DocumentID()
    #expect(reasons(input(duplicateOf: other)) == [.duplicate(of: other)])
    #expect(reasons(input(hasConflict: true)) == [.iCloudConflict])
}

@Test func reportsEveryProblem() {
    let usual = FolderID(), other = DocumentID()
    #expect(reasons(input(
        sender: "Allianz", date: day("2027-01-01"), referenceYear: 2024, folder: taxes, text: "zu kurz",
        earlier: [usual, usual], duplicateOf: other, hasConflict: true)) == [
            .tooLittleText, .dateInFuture, .dateNotInText, .senderNotInText, .yearNotInText,
            .contradictsPastFiling(usualFolder: usual), .duplicate(of: other), .iCloudConflict,
        ])
    #expect(reasons(input(
        sender: nil, date: nil, folder: nil, text: "", earlier: [usual, usual], duplicateOf: other, hasConflict: true)) == [
            .noFolderFits, .tooLittleText, .dateMissing, .senderMissing, .duplicate(of: other), .iCloudConflict,
        ])
    #expect(reasons(input(sender: nil, date: nil, referenceYear: nil, folder: taxes, text: "")) == [
        .tooLittleText, .dateMissing, .senderMissing, .yearMissing,
    ])
}

@Test func usesTheThresholds() {
    let strict = CheckThresholds(minimumCharacters: 1000, senderSimilarity: 1, contradictingFilings: 1)
    let usual = FolderID()
    let misread = input(text: letter.replacing("Versicherung", with: "Versicherunq"), earlier: [usual])
    #expect(reasons(misread) == [])
    #expect(DocumentChecker(thresholds: strict).reasons(for: misread)
            == [.tooLittleText, .senderNotInText, .contradictsPastFiling(usualFolder: usual)])
}

// MARK: Samples

private func check(
    _ sample: SampleDocument, sender: String? = nil, referenceYear: Int?, subfolderPerYear: Bool? = nil
) -> [ReviewReason] {
    reasons(input(
        sender: sender ?? (sample.senderContains.isEmpty ? nil : sample.senderContains), date: sample.date, referenceYear: referenceYear,
        folder: sample.acceptedFolders.first.map { folder($0, subfolderPerYear: subfolderPerYear ?? ($0 == "Steuern")) },
        text: sample.text))
}

/// Two of the samples are about the year before.
private func year(of sample: SampleDocument) -> Int? {
    ["steuerbescheid", "lohnsteuerbesch"].contains(sample.id) ? 2025 : sample.date?.year
}

/// Its only dates belong to the two balances.
private let withoutDateOfIssue = "kontoauszug"

@Test(arguments: SampleDocuments.all.filter { !$0.belongsInReview && $0.id != withoutDateOfIssue })
func filesTheSamples(sample: SampleDocument) { #expect(check(sample, referenceYear: year(of: sample)) == []) }

/// The names as a model returns them.
@Test(arguments: [
    ("hausrat", "Musterhaus Versicherung AG"), ("arzt", "Dr. med. Jürgen Beispiel"), ("steuerbescheid", "Finanzamt Musterstadt"),
    ("kfzsteuer", "Hauptzollamt Beispielhausen"), ("kfzversicherung", "Nordlicht Autoversicherung a.G."),
    ("werkstatt", "Autohaus Schrauber GmbH"), ("kontoauszug", "Sparbank Musterstadt eG"), ("depot", "Depotbank Beispiel AG"),
    ("gehalt", "Beispiel Software GmbH"), ("lohnsteuerbesch", "Beispiel Software GmbH"), ("mieterhoehung", "Hausverwaltung Klee"),
    ("strom", "Stadtwerke Musterstadt GmbH"), ("waschmaschine", "Elektro Blitz Fachmarkt"),
    ("personalausweis", "Stadt Musterstadt, Bürgeramt"), ("bussgeld", "Stadt Beispielhausen, Ordnungsamt"),
    ("krankenkasse", "Muster-BKK"), ("arbeitsvertrag", "Beispiel Software GmbH"),
])
func filesTheSamplesWithFullNames(id: String, sender: String) throws {
    let sample = try #require(SampleDocuments.all.first { $0.id == id })
    #expect(sender.contains(sample.senderContains))
    #expect(check(sample, sender: sender, referenceYear: year(of: sample)) == (id == withoutDateOfIssue ? [.dateDoubtful] : []))
}

@Test(arguments: [
    ("rezept", [ReviewReason.noFolderFits, .dateMissing, .senderMissing]), ("verein", [.noFolderFits]),
    ("unleserlich", [.noFolderFits, .tooLittleText, .dateMissing, .senderMissing]),
])
func leavesTheOtherSamplesForReview(id: String, expected: [ReviewReason]) throws {
    let sample = try #require(SampleDocuments.all.first { $0.id == id })
    #expect(sample.belongsInReview)
    #expect(check(sample, referenceYear: nil) == expected)
}

@Test(arguments: ["steuerbescheid", "lohnsteuerbesch", "depot", "mieterhoehung"])
func findsTheReferenceYearOfTheSamples(id: String) throws {
    let sample = try #require(SampleDocuments.all.first { $0.id == id })
    #expect(check(sample, referenceYear: 2025, subfolderPerYear: true) == [])
    #expect(check(sample, referenceYear: 2026, subfolderPerYear: true) == [.yearDoubtful])
    #expect(check(sample, referenceYear: 2024, subfolderPerYear: true) == [.yearNotInText])
}
