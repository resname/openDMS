import Foundation
import OpenDMSCore
import Testing
@testable import OpenDMSSamples

@Test func loadsTheInventedSamples() {
    #expect(SampleDocuments.all.count == 20)
    #expect(SampleDocuments.folders.count == 9)
    #expect(SampleDocuments.all.filter(\.belongsInReview).count == 3)
}

@Test func mapsTheFieldsOfTheSamples() throws {
    #expect(SampleDocuments.folders.first == FolderChoice(
        name: "Arbeit", details: "Arbeitsvertrag, Gehaltsabrechnung, Urlaub, Betriebsrente und andere Schreiben des Arbeitgebers"))
    let household = try #require(SampleDocuments.all.first { $0.id == "hausrat" })
    #expect(household.acceptedFolders == ["Versicherungen"])
    #expect(household.senderContains == "Musterhaus")
    #expect(household.date == CalendarDate(iso: "2026-03-14"))
    #expect(household.text.hasPrefix("Musterhaus Versicherung AG"))
    #expect(SampleDocuments.all.first { $0.id == "rezept" }?.date == nil)
}

@Test func samplesOnlyAcceptKnownFolders() {
    let names = Set(SampleDocuments.folders.map(\.name))
    #expect(SampleDocuments.all.allSatisfy { names.isSuperset(of: $0.acceptedFolders) })
    #expect(Set(SampleDocuments.all.map(\.id)).count == SampleDocuments.all.count)
}

/// A mistyped date must not look like a document without one.
@Test(arguments: ["2026-02-30", "14.03.2026", " "])
func refusesAWrongDate(date: String) throws {
    #expect(throws: DecodingError.self) { try SampleDocuments.decode(samples(date: date)) }
}

@Test func acceptsAnEmptyDate() throws {
    #expect(try SampleDocuments.decode(samples(date: "")).documents.map(\.date) == [nil])
    #expect(try SampleDocuments.decode(samples(date: "2026-03-14")).documents.map(\.date?.iso) == ["2026-03-14"])
}

private func samples(date: String) -> Data {
    Data("""
        {"folders": [], "documents": [{"id": "a", "acceptedFolders": [], "belongsInReview": true,
        "senderContains": "", "date": "\(date)", "text": ""}]}
        """.utf8)
}
