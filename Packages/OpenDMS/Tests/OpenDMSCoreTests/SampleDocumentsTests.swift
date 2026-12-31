import OpenDMSCore
import OpenDMSSamples
import Testing

@Test func loadsTheInventedSamples() {
    #expect(SampleDocuments.all.count == 20)
    #expect(SampleDocuments.folders.count == 9)
    #expect(SampleDocuments.all.filter(\.belongsInReview).count == 3)
}

@Test func mapsTheFieldsOfTheSamples() throws {
    #expect(SampleDocuments.folders.first == FolderChoice(
        name: "Arbeit", details: "Arbeitsverträge, Gehaltsabrechnungen, Schreiben vom Arbeitgeber"))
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
