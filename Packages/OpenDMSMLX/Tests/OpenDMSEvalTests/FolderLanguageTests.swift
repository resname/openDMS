import CryptoKit
import Foundation
import OpenDMSCore
import OpenDMSSamples
import Testing
@testable import opendms_eval

private func checksum(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// Everything that the model is told before a document.
private func instructions(_ folders: [Folder]) -> String {
    PromptBuilder.instructions(
        folders: folders.map { FolderChoice(name: $0.path, details: $0.details) },
        examples: [FilingExample(sender: "S", documentType: "T", title: "U", folder: folders[0].path)])
}

/// The checksum is that of the version that made the numbers of the report part.
@Test func withoutTheOptionThePromptIsTheMeasuredOne() throws {
    let language = try Options([], allowed: ["--folders"]).folderLanguage()
    #expect(language == .german)
    let prompt = instructions(StarterFolders.all(language))
    #expect(prompt == instructions(SampleDocuments.starterFolders))
    #expect(checksum(prompt) == "7fa26089cc31cfa1db9bca609cfe5a95d357564618b40d026eec061c9e91dfe9")
    for part in EvaluationSet.Part.allCases {
        for document in try EvaluationSet.load(part).documents {
            #expect(ExpectedFiling(document, language).folders == document.acceptedFolders)
        }
    }
}

@Test func takesTheEnglishStarterSet() throws {
    #expect(try Options(["--folders", "English"], allowed: ["--folders"]).folderLanguage() == .english)
    #expect(throws: UsageError.self) { try Options(["--folders", "french"], allowed: ["--folders"]).folderLanguage() }
    let folders = StarterFolders.all(.english)
    #expect(folders.map { "\($0.path)|\($0.details)|\($0.subfolderPerYear)" }
        == StarterSet.folders(.english).map { "\($0.name)|\($0.details)|\($0.subfolderPerYear)" })
    #expect(folders.allSatisfy(\.isActive) && Set(folders.map(\.id)).count == 9)
    // That of the measurement on 2027-01-02. After a change, its result says nothing anymore.
    #expect(checksum(instructions(folders)) == "c0fe8bfd21a2eb4aae1898e04b423732c67383ca4b8e59a70b174e32adb7a998")
}

/// A folder without a counterpart, or two with the same one, would make right answers wrong.
@Test func everyGermanFolderHasOneEnglishFolder() throws {
    let german = StarterSet.folders(.german), english = StarterSet.folders(.english)
    #expect(Set(StarterFolders.english.keys) == Set(german.map(\.name)) && StarterFolders.english.count == german.count)
    #expect(Set(StarterFolders.english.values) == Set(english.map(\.name)))
    for folder in german {
        let other = try #require(english.first { $0.name == StarterFolders.english[folder.name] })
        #expect(other.subfolderPerYear == folder.subfolderPerYear)
    }
    for part in EvaluationSet.Part.allCases {
        for document in try EvaluationSet.load(part).documents {
            let expected = ExpectedFiling(document, .english)
            #expect(expected.folders.count == document.acceptedFolders.count)
            #expect(expected.folders.allSatisfy { name in english.contains { $0.name == name } })
            #expect(expected.senders == document.acceptedSenders && expected.dates == document.acceptedDates
                && expected.years == document.acceptedYears)
        }
    }
}
