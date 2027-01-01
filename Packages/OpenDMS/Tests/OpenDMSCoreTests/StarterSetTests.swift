import OpenDMSCore
import OpenDMSSamples
import Testing

/// The accuracy is measured with the folders of the samples, so the app has to create the same ones.
@Test func germanStarterSetIsTheOneOfTheSamples() {
    let folders = StarterSet.folders(.german)
    let year = ". Ein Unterordner pro Steuerjahr"
    #expect(folders.map(\.name) == SampleDocuments.folders.map(\.name))
    #expect(folders.map(\.details) == SampleDocuments.folders.map { $0.name == "Steuern" ? $0.details + year : $0.details })
}

@Test(arguments: [(StarterSet.Language.german, "_Eingang", "Steuern"), (.english, "_Inbox", "Taxes")])
func onlyTaxesHaveOneSubfolderPerYear(language: StarterSet.Language, inbox: String, taxes: String) {
    let folders = StarterSet.folders(language)
    #expect(StarterSet.inboxName(language) == inbox)
    #expect(folders.count == 9 && Set(folders.map(\.name)).count == 9)
    #expect(folders.filter(\.subfolderPerYear).map(\.name) == [taxes])
    #expect(folders.allSatisfy { !$0.details.isEmpty })
}
