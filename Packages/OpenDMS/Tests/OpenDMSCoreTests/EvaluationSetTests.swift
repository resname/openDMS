import Foundation
import OpenDMSCore
import Testing
@testable import OpenDMSSamples

private func set(_ document: String, today: String = "2026-12-31") -> Data {
    Data(#"{"note": "", "today": "\#(today)", "documents": [\#(document)]}"#.utf8)
}

private func document(
    kind: String = "table", folders: String = #"["Auto"]"#, senders: String = #"["Schrauber"]"#,
    dates: String = #"["2026-09-02"]"#, years: String? = nil, pages: String = #"[["Autohaus", "SCHRAUBER"], ["2.9.2026"]]"#,
    unusualDate: Bool? = nil
) -> String {
    #"{"id": "a", "kind": "\#(kind)", "acceptedFolders": \#(folders), "acceptedSenders": \#(senders), "#
        + #""acceptedDates": \#(dates), \#(years.map { #""acceptedYears": \#($0), "# } ?? "")\#(unusualDate.map { #""unusualDate": \#($0), "# } ?? "")"pages": \#(pages)}"#
}

@Test func readsAnEvaluationDocument() throws {
    let evaluation = try EvaluationSet.decode(set(document()))
    #expect(evaluation.today.iso == "2026-12-31")
    #expect(evaluation.documents == [EvaluationDocument(
        id: "a", kind: .table, acceptedFolders: ["Auto"], acceptedSenders: ["Schrauber"],
        acceptedDates: [CalendarDate(iso: "2026-09-02")!], acceptedYears: [], pages: ["Autohaus\nSCHRAUBER", "2.9.2026"])])
}

@Test(arguments: [
    document(kind: "letter"), document(folders: #"["Garten"]"#), document(folders: "[]"),
    document(kind: "noFolder"), document(senders: #"["Schraubär"]"#), document(senders: #"[""]"#),
    document(dates: #"["2026-02-30"]"#), document(pages: "[]"), document(pages: #"[["Schrauber 2.9.2026"], [" "]]"#),
    document(senders: #"["Autohaus Schrauber Bonn"]"#), document(dates: #"["2026-09-03"]"#),
    document(folders: #"["Steuern"]"#, years: "[2025]"),
    // Only taxes have a folder for each year.
    document(folders: #"["Steuern"]"#), document(years: "[2026]"), "\(document()), \(document())",
])
func refusesAWrongEvaluationDocument(document: String) {
    #expect(throws: DecodingError.self) { try EvaluationSet.decode(set(document)) }
}

/// Such a document stays in the set, so that the measurement is honest.
@Test func acceptsADateThatOnlyAPersonCanRead() throws {
    let pages = #"[["Autohaus Schrauber", "am zweiten Tag des Monats September 2026"]]"#
    #expect(throws: DecodingError.self) { try EvaluationSet.decode(set(document(pages: pages))) }
    #expect(throws: DecodingError.self) { try EvaluationSet.decode(set(document(pages: pages, unusualDate: false))) }
    let documents = try EvaluationSet.decode(set(document(pages: pages, unusualDate: true))).documents
    #expect(documents.first?.acceptedDates == [CalendarDate(iso: "2026-09-02")!])

    // Everything else is still checked.
    for wrong in [
        document(senders: #"["Bonn"]"#, pages: pages, unusualDate: true), document(dates: #"["2026-02-30"]"#, unusualDate: true),
        document(folders: #"["Steuern"]"#, years: "[2025]", pages: pages, unusualDate: true),
    ] {
        #expect(throws: DecodingError.self) { try EvaluationSet.decode(set(wrong)) }
    }
}

@Test func acceptsWhatADocumentDoesNotHave() throws {
    for valid in [
        document(senders: "[]", dates: "[]"), document(kind: "noFolder", folders: "[]"), document(kind: "misleading", folders: "[]"),
        document(folders: #"["Steuern"]"#, years: "[2026]"), document(senders: #"["Schrauber GmbH", "Autohaus Schrauber"]"#), document(folders: #"["Steuern", "Auto"]"#, years: "[]"),
    ] {
        #expect(try EvaluationSet.decode(set(valid)).documents.count == 1)
    }
}

@Test func onlyTheTaxFolderHasAYear() {
    #expect(SampleDocuments.starterFolders.map(\.path) == SampleDocuments.folders.map(\.name))
    #expect(SampleDocuments.starterFolders.map(\.details) == SampleDocuments.folders.map(\.details))
    #expect(SampleDocuments.starterFolders.filter(\.subfolderPerYear).map(\.path) == ["Steuern"])
    #expect(SampleDocuments.starterFolders.allSatisfy { $0.isActive })
}

/// The parts that are there. The report part is written by someone else.
private let parts = EvaluationSet.Part.allCases.filter(\.exists)

@Test(arguments: parts.filter(\.isSeries))
func theSeriesHaveExceptions(part: EvaluationSet.Part) throws {
    let evaluation = try EvaluationSet.load(part)
    #expect(evaluation.documents.count >= 40)
    #expect(Set(evaluation.documents.map(\.kind)) == [.usual, .exception])
    #expect(evaluation.documents.count { $0.kind == .exception } >= 5)
    #expect(evaluation.documents.flatMap(\.acceptedDates).allSatisfy { $0 <= evaluation.today })
}

@Test(arguments: parts.filter { !$0.isSeries })
func theInventedSetIsLargeAndMixed(part: EvaluationSet.Part) throws {
    let evaluation = try EvaluationSet.load(part)
    #expect(evaluation.documents.count >= (part == .tuning ? 35 : 30))
    #expect(evaluation.documents.count { $0.acceptedFolders.isEmpty } >= 5)
    #expect(Set(evaluation.documents.map(\.kind)) == Set(EvaluationDocument.Kind.allCases).subtracting([.usual, .exception]))
    #expect(evaluation.documents.flatMap(\.acceptedDates).allSatisfy { $0 <= evaluation.today })
}

/// The same for both parts and the samples: nothing may be in two of them.
@Test func noDocumentIsInTwoParts() throws {
    let documents = try parts.flatMap { try EvaluationSet.load($0).documents }
    let ids = documents.map(\.id) + SampleDocuments.all.map(\.id)
    #expect(Set(ids).count == ids.count)
    let texts = documents.map { $0.pages.joined() } + SampleDocuments.all.map(\.text)
    #expect(Set(texts).count == texts.count)
}

/// Names only the page, because whoever tunes must not read the report part.
@Test(arguments: parts)
func everyPageFitsOnPaper(part: EvaluationSet.Part) throws {
    let tooLong = try EvaluationSet.load(part).documents.flatMap { document in
        document.pages.indices.filter {
            (try? SampleRenderer().jpeg(document.pages[$0], quality: .clean, exifOrientation: 1)) == nil
        }.map { "\(document.id), page \($0 + 1)" }
    }
    #expect(tooLong == [])
}
