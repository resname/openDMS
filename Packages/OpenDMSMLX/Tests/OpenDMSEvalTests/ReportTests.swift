import Foundation
import OpenDMSCore
import Testing
@testable import opendms_eval

private let folders = [folder("Auto"), folder("Behörden"), folder("Steuern", subfolderPerYear: true)]

private func folder(_ path: String, subfolderPerYear: Bool = false) -> Folder {
    Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: subfolderPerYear, isActive: true)
}

private let day = CalendarDate(iso: "2026-03-14")!
private let known = ExpectedFiling(folders: ["Auto"], senders: ["Autohaus Müller"], dates: [day], years: [])

/// Names, senders and titles that would be noticed in a report.
private func result(
    _ expectation: ExpectedFiling = known, folder: String? = "Auto", sender: String? = "Autohaus Müller",
    date: CalendarDate? = day, year: Int? = nil, reasons: [ReviewReason] = [],
    isConfirmedKind: Bool = false, seconds: Double = 2
) -> DocumentResult {
    let metadata = DocumentMetadata(
        documentType: "Geheimtyp", sender: sender, date: date, referenceYear: year, title: "Geheimtitel", tags: ["Geheimwort"])
    return result(expectation, .success(Analysis(
        pages: [PageText(page: 1, text: "Geheimtext", source: .ocr)],
        suggestion: Suggestion(metadata: metadata, folderName: folder, suggestedFolder: "Geheimordner"), reasons: reasons,
        isConfirmedKind: isConfirmedKind, attempts: 1,
        duration: .seconds(seconds))))
}

private func result(
    _ expectation: ExpectedFiling = known, _ outcome: Result<Analysis, any Error>, repeats: Int = 0
) -> DocumentResult {
    DocumentResult(
        name: "Auto/Geheimakte.pdf", kind: "table", expectation: expectation, outcome: outcome, repeats: repeats, folders: folders)
}

private func withoutSuggestion(_ reason: ReviewReason) -> Result<Analysis, any Error> {
    .success(Analysis(pages: [], suggestion: nil, reasons: [reason], isConfirmedKind: false, attempts: 1, duration: .seconds(1)))
}

private struct TellingError: Error { let path = "/Users/geheim/Geheimakte.pdf" }

private func report(_ results: [DocumentResult], knowsAllFields: Bool = true) -> String {
    Report(rows: [.init(name: "4b photo", results: results, memory: 4_100_000_000)], knowsAllFields: knowsAllFields).text
}

/// The values of the only row of a table, by the title of the column.
private func cells(_ text: String, below title: String = "If the checks alone decided:") throws -> [String: String] {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    func parts(_ line: Substring) -> [String] {
        line.replacing(/\ {2,}/, with: "\t").split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    let start = try #require(lines.firstIndex { $0 == title })
    let titles = parts(lines[start + 1]), values = parts(lines[start + 2])
    try #require(titles.count == values.count)
    return Dictionary(uniqueKeysWithValues: zip(titles, values))
}

// MARK: Report

@Test func countsEveryDocumentExactlyOnce() throws {
    let text = report([
        result(seconds: 1), result(seconds: 2), result(folder: "Behörden", seconds: 3),
        result(sender: "Lackiererei Schmidt", seconds: 6),
        result(date: nil, reasons: [.dateMissing], seconds: 7), result(reasons: [.dateNotInText, .iCloudConflict], seconds: 8),
        result(known, withoutSuggestion(.modelRefused), repeats: 1), result(known, .failure(FileStoreError.notFound), repeats: 2),
    ])
    #expect(try cells(text) == [
        "Model": "4b photo", "Documents": "8", "Folder right": "5", "To review": "3", "Filed and right": "2",
        "Filed and WRONG": "2", "Refused": "1", "Failed": "1", "Repeats": "3", "Median s": "3.0", "Memory": "4.1 GB",
    ])
    #expect(text.contains("\nFiled and WRONG (4b photo): folder 1, sender 1\n"))
    #expect(text.contains(
        "\nReview reasons (4b photo): dateMissing 1, dateNotInText 1, iCloudConflict 1, modelRefused 1\n"))
    #expect(text.contains("\nFailed (4b photo): notFound 1\n"))
    #expect(text.contains(
        "\nAnswers right (4b photo): sender 5, of these misspelled 0, date 5; in review although everything was right: 1\n"))
}

/// Everything else about the document is right, and its kind is confirmed.
@Test func countsIncompleteTextLikeEveryOtherReason() throws {
    let text = report([result(isConfirmedKind: true), result(reasons: [.textIncomplete], isConfirmedKind: true)])
    #expect(try cells(text)["To review"] == "1")
    #expect(try cells(text)["Filed and right"] == "1")
    #expect(text.contains("\nReview reasons (4b photo): textIncomplete 1\n"))
}

@Test func showsNothingFromADocument() {
    let results = [
        result(), result(folder: "Behörden"), result(sender: "Geheimsender", reasons: [.senderNotInText]),
        result(reasons: [.contradictsPastFiling(usualFolder: FolderID()), .duplicate(of: DocumentID())]),
        result(known, .failure(TellingError())), result(known, .failure(ClassifierError.unavailable(.notReady))),
        result(known, .failure(TextRecognitionError.notLocal)), result(known, .failure(FileStoreError.other(5))),
    ]
    for knowsAllFields in [true, false] {
        let text = report(results, knowsAllFields: knowsAllFields)
        for secret in ["geheim", "müller", "autohaus", "auto/", "behörden", "2026", "users", "/", ".pdf"] {
            #expect(!text.lowercased().contains(secret), "\(secret)")
        }
        #expect(text.contains("Failed (4b photo): TellingError 1, notLocal 1, other 1, unavailable(") )
        // Nor the IDs that some reasons carry.
        #expect(text.contains("contradictsPastFiling 1, duplicate 1, senderNotInText 1\n"))
    }
}

@Test func saysWhatItDoesNotKnow() {
    let text = report([result(ExpectedFiling(folders: ["Auto"]))], knowsAllFields: false)
    #expect(text.contains("mistakes in those are NOT counted"))
    #expect(!text.contains("Answers right"))
    // The order of the files is not the order in which they came, so earlier decisions say nothing.
    #expect(!text.contains("complete rule") && !text.contains("Filed alone"))
    #expect(!report([result()]).contains("NOT counted"))
}

@Test func reportsARunWithoutAnyResult() throws {
    let values = try cells(report([result(known, .failure(ClassifierError.unavailable(.notReady)))]))
    #expect(values["Median s"] == "-")
    #expect(values["Folder right"] == "0")
}

// MARK: What is right

@Test func comparesEveryField() {
    #expect(result().wrong == [])
    #expect(result(folder: "Behörden").wrong == [.folder])
    #expect(result(folder: nil, reasons: [.noFolderFits]).wrong == [.folder])
    #expect(result(sender: nil).wrong == [.sender])
    #expect(result(date: CalendarDate(iso: "2026-03-15")).wrong == [.date])
    #expect(result(date: nil).wrong == [.date])
}

/// The whole name would be in the name of the file, with everything that is added or missing.
@Test func acceptsOnlyTheWholeSender() {
    for right in ["AUTOHAUS MÜLLER GmbH", "Autohaus-Müller", "Auto Haus Müller,"] {
        #expect(result(sender: right).wrong == [] && !result(sender: right).senderIsMisspelled, "\(right)")
    }
    for wrong in ["Müller", "Autohaus Miller", "Autohaus Müller Bonn", "Autohaus Müller, Herrn Muster", "Autohaus"] {
        #expect(result(sender: wrong).wrong == [.sender] && !result(sender: wrong).senderIsMisspelled, "\(wrong)")
    }
    #expect(result(sender: "Autohaus Muller").wrong == [])
    #expect(result(sender: "Autohaus Muller").senderIsMisspelled)
    #expect(report([result(sender: "Autohaus Muller"), result()]).contains("sender 2, of these misspelled 1, date 2"))
    // With two spellings of a name, one that is exact is enough.
    let both = ExpectedFiling(folders: ["Auto"], senders: ["Muller", "Müller"], dates: [day], years: [])
    #expect(!result(both, sender: "Müller").senderIsMisspelled)
    // Nobody noted a name.
    #expect(!result(ExpectedFiling(folders: ["Auto"]), sender: "Muller").senderIsMisspelled)
}

/// File systems return names in decomposed Unicode.
@Test func comparesFoldersInAnyUnicodeForm() {
    let expectation = ExpectedFiling(folders: ["Behörden".decomposedStringWithCanonicalMapping])
    #expect(result(expectation, folder: "Behörden").wrong == [])
}

@Test func whatADocumentDoesNotHaveMustStayEmpty() {
    let nothing = ExpectedFiling(folders: [], senders: [], dates: [], years: [])
    #expect(result(nothing, folder: nil, sender: nil, date: nil).wrong == [])
    #expect(result(nothing).wrong == [.folder, .sender, .date])
    #expect(result(nothing).verdict == .filedWrong)
}

@Test func comparesTheYearOnlyWhereItDecidesTheFolder() {
    let taxes = ExpectedFiling(folders: ["Steuern", "Auto"], senders: ["Autohaus Müller"], dates: [day], years: [2025])
    #expect(result(taxes, folder: "Steuern", year: 2025).wrong == [])
    #expect(result(taxes, folder: "Steuern", year: 2026).wrong == [.year])
    #expect(result(taxes, folder: "Steuern", year: nil, reasons: [.yearMissing]).wrong == [.year])
    #expect(result(taxes, folder: "Auto", year: 2026).wrong == [])
    #expect(result(known, folder: "Steuern", year: 2026).wrong == [.folder])
}

@Test func whatNobodyNotedCannotBeWrong() {
    let folderOnly = ExpectedFiling(folders: ["Auto"])
    #expect(result(folderOnly, sender: nil, date: nil).wrong == [])
    #expect(result(folderOnly, folder: "Behörden").wrong == [.folder])
}

/// A document that has to be reviewed anyway is not there in vain.
@Test func countsOnlyNeedlessReviews() {
    let nowhere = ExpectedFiling(folders: [], senders: ["Autohaus Müller"], dates: [day], years: [])
    let undated = ExpectedFiling(folders: ["Auto"], senders: ["Autohaus Müller"], dates: [], years: [])
    let text = report([
        result(nowhere, folder: nil, reasons: [.noFolderFits]), result(undated, date: nil, reasons: [.dateMissing]),
        result(reasons: [.senderNotInText]),
    ])
    #expect(text.contains("in review although everything was right: 1\n"))

    let noYear = ExpectedFiling(folders: ["Steuern"], senders: ["Autohaus Müller"], dates: [day], years: [])
    #expect(report([result(noYear, folder: "Steuern", reasons: [.yearMissing])]).contains("was right: 0\n"))
}

@Test func countsTitlesThatAreSurelyBad() {
    func title(_ text: String) -> DocumentResult {
        let metadata = DocumentMetadata(
            documentType: "", sender: "Autohaus Müller", date: day, referenceYear: nil, title: text, tags: [])
        return result(known, .success(Analysis(
            pages: [], suggestion: Suggestion(metadata: metadata, folderName: "Auto", suggestedFolder: nil), reasons: [],
            isConfirmedKind: false, attempts: 2, duration: .zero)))
    }
    let text = report([title("Rechnung Autohaus Müller"), title("BESTÄTIGUNG"), title("Rechnung"), title("Inspektion")])
    #expect(text.contains("\nTitles (4b photo): only a general word 2, repeats the sender 1\n"))
    #expect(text.contains("\nSecond tries (4b photo): 4\n"))
    #expect(!report([title("Inspektion")]).contains("Titles (4b"))
}

// MARK: Details

@Test func detailsNameEverythingOnOneLine() throws {
    let lines = [
        Report.detailsLine(of: result(sender: "Mül\tler\nGmbH", reasons: [.senderNotInText]), in: "4b photo"),
        Report.detailsLine(of: result(known, .failure(TellingError())), in: "4b photo"),
        Report.detailsLine(of: result(ExpectedFiling(folders: [])), in: "4b photo"),
    ]
    let columns = Report.detailsHeader.split(separator: "\t").count
    for line in lines {
        #expect(line.split(separator: "\t", omittingEmptySubsequences: false).count == columns)
        #expect(!line.contains("\n"))
        #expect(line.contains("Geheimakte.pdf"))
    }
    #expect(lines[0].contains("Mül ler GmbH"))
    #expect(lines[0].contains("Geheimtitel"))

    func value(_ column: String, _ result: DocumentResult) throws -> Substring {
        let index = try #require(Report.detailsHeader.split(separator: "\t").firstIndex { $0 == column })
        return Report.detailsLine(of: result, in: "4b").split(separator: "\t", omittingEmptySubsequences: false)[index]
    }
    #expect(try value("Repeats", result(known, .failure(TellingError()), repeats: 2)) == "2")
    #expect(try value("With the rule", result()) == "review")
    #expect(try value("With the rule", result(ExpectedFiling(folders: ["Auto"]))) == "")
}

// MARK: Automatic filing

@Test func countsWhatTheCompleteRuleFiles() throws {
    let text = report([
        result(isConfirmedKind: true), result(isConfirmedKind: true), result(folder: "Behörden", isConfirmedKind: true),
        result(), result(sender: "Lackiererei Schmidt"), result(reasons: [.dateDoubtful], isConfirmedKind: true),
        result(known, withoutSuggestion(.modelRefused)), result(known, .failure(TellingError())),
    ])
    #expect(try cells(text, below: "With the complete rule for automatic filing:") == [
        "Model": "4b photo", "Asked": "4", "Of these all right": "2", "Filed alone and right": "2", "Filed alone and WRONG": "1",
        "Failed": "1",
    ])
    #expect(text.contains("\nFiled alone and WRONG (4b photo): folder 1\n"))
    #expect(try cells(text)["Filed and WRONG"] == "2")
}

/// The gate of E2 counts a letter once, in however many qualities it is filed wrong.
@Test func countsDifferentLettersFiledAloneAndWrong() {
    func letter(_ name: String, isWrong: Bool) -> DocumentResult {
        let analysis = result(folder: isWrong ? "Behörden" : "Auto", isConfirmedKind: true).outcome
        return DocumentResult(name: name, kind: "", expectation: known, outcome: analysis, repeats: 0, folders: folders)
    }
    func row(_ name: String, wrong: Set<String>) -> Report.Row {
        .init(name: name, results: ["Geheim-1", "Geheim-2", "Geheim-3"].map { letter($0, isWrong: wrong.contains($0)) }, memory: 0)
    }
    let rows = [
        row("4b clean", wrong: ["Geheim-1"]), row("4b photo", wrong: ["Geheim-1", "Geheim-3"]), row("4b worn", wrong: []),
        row("9b clean", wrong: []), row("9b photo", wrong: []),
    ]
    let text = Report(rows: rows, knowsAllFields: true).text
    #expect(text.contains("\nDifferent documents filed alone and WRONG in any quality: 4b 2, 9b 0\n"))
    #expect(!text.contains("Geheim"))
    #expect(!Report(rows: [rows[0]], knowsAllFields: true).text.contains("Different documents filed"))
}

@Test func theSimulatedUserDecidesRightly() throws {
    var user = SimulatedUser()
    user.decide(result(), folders: folders)
    #expect(user.folders(sender: "autohaus müller", type: "Geheimtyp").confirming == [folders[0].id])
    #expect(user.folders(sender: "Autohaus Müller", type: "Brief") == .none)
    // Wrong folder and sender: both are corrected.
    user.decide(result(folder: "Behörden", sender: "Müller"), folders: folders)
    #expect(user.folders(sender: "Autohaus Müller", type: "Geheimtyp").confirming == [folders[0].id, folders[0].id])
    #expect(user.folders(sender: "Müller", type: "Geheimtyp") == .none)

    // A lost umlaut can only speak against filing alone.
    #expect(user.folders(sender: "Autohaus Muller", type: "Geheimtyp")
        == EarlierFilings(confirming: [], possible: [folders[0].id, folders[0].id]))

    // Any accepted folder is left as it is.
    let either = ExpectedFiling(folders: ["Auto", "Behörden"], senders: ["Amt"], dates: [day], years: [])
    user.decide(result(either, folder: "Behörden", sender: "Amt"), folders: folders)
    #expect(user.folders(sender: "Amt", type: "Geheimtyp").confirming == [folders[1].id])
}

/// Otherwise a mistake would confirm itself.
@Test func whatIsFiledAloneIsNoDecision() {
    var user = SimulatedUser()
    user.decide(result(isConfirmedKind: true), folders: folders)
    user.decide(result(folder: "Behörden", isConfirmedKind: true), folders: folders)
    user.decide(result(ExpectedFiling(folders: [], senders: ["Amt"])), folders: folders)
    user.decide(result(known, .failure(TellingError())), folders: folders)
    #expect(user.decisions.isEmpty)
}

/// The user files it by hand. Nobody knows a type then, so it cannot confirm anything.
@Test func decidesAboutADocumentWithoutASuggestion() {
    var user = SimulatedUser()
    user.decide(result(known, withoutSuggestion(.modelRefused)), folders: folders)
    user.decide(result(ExpectedFiling(folders: []), withoutSuggestion(.modelRefused)), folders: folders)
    #expect(user.decisions.map(\.folder.id) == [folders[0].id])
    #expect(user.decisions.map(\.metadata.sender) == ["Autohaus Müller"])
    #expect(user.folders(sender: "Autohaus Müller", type: "") == .none)
    #expect(user.examples(for: "Autohaus Müller").map(\.folder) == ["Auto"])
}

@Test func showsTheLatestDecisionsOfTheSameSender() {
    var user = SimulatedUser()
    for name in ["Stadtwerke Bonn", "Autohaus Müller", "Stadtwerke Bonn", "Stadtwerke Bonn", "Stadtwerke Bonn"] {
        user.decide(result(ExpectedFiling(folders: ["Behörden"], senders: [name]), folder: "Behörden", sender: name), folders: folders)
    }
    #expect(user.examples(for: "Brief der Stadtwerke Bonn GmbH").map(\.sender) == ["Stadtwerke Bonn", "Stadtwerke Bonn", "Stadtwerke Bonn"])
    #expect(user.examples(for: "Autohaus Müller GmbH") == [
        FilingExample(sender: "Autohaus Müller", documentType: "Geheimtyp", title: "Geheimtitel", folder: "Behörden"),
    ])
    #expect(user.examples(for: "Ein anderer Brief") == [])
}
