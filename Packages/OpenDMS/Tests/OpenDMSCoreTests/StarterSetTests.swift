import OpenDMSCore
import OpenDMSSamples
import Testing

/// The accuracy is measured with the folders of the samples, and `MeasuredModels` only knows the model and the
/// prompt. So the app has to send exactly the same names and descriptions, in the same order.
@Test func germanStarterSetIsTheOneOfTheSamples() {
    let folders = StarterSet.folders(.german).map { FolderChoice(name: $0.name, details: $0.details) }
    #expect(folders == SampleDocuments.folders)
}

@Test(arguments: [(StarterSet.Language.german, "_Eingang", "Steuern"), (.english, "_Inbox", "Taxes")])
func onlyTaxesHaveOneSubfolderPerYear(language: StarterSet.Language, inbox: String, taxes: String) {
    let folders = StarterSet.folders(language)
    #expect(StarterSet.inboxName(language) == inbox)
    #expect(folders.count == 9 && Set(folders.map(\.name)).count == 9)
    #expect(folders.filter(\.subfolderPerYear).map(\.name) == [taxes])
    #expect(folders.allSatisfy { !$0.details.isEmpty })
}
