import Foundation
import OpenDMSCore
import OpenDMSSamples
import Testing
@testable import opendms_eval

// MARK: Paths

@Test func hidesTheHomeFolder() {
    func clean(_ text: String) -> String { withoutHomeFolder(text, home: "/Users/änn b") }
    #expect(clean("open /Users/änn b/Scans/a.pdf: no") == "open ~/Scans/a.pdf: no")
    #expect(clean("file:///Users/%C3%A4nn%20b/a.pdf, /Users/änn b") == "file://~/a.pdf, ~")
    #expect(clean("/Users/änn bc/a.pdf") == "/Users/änn bc/a.pdf")
    #expect(!withoutHomeFolder("\(URL.homeDirectory.appending(path: "a"))").contains(NSHomeDirectory()))
}

@Test func errorsDoNotNameTheUser() {
    let file = URL.homeDirectory.appending(path: "missing-\(UUID().uuidString)/a.json")
    #expect(throws: (any Error).self) {
        do { _ = try Data(contentsOf: file) } catch {
            #expect("\(error)".contains(NSHomeDirectory()))
            #expect(!Main.describe(error).contains(NSHomeDirectory()))
            throw error
        }
    }
}

// MARK: Options

@Test func readsTheOptions() throws {
    let options = try Options(
        ["~/Scans", "--models", "2b,4B,apple", "--details", "~/out.tsv", "--models-folder", "/tmp/m"],
        allowed: ["--models", "--details"], takesFolder: true)
    #expect(try options.modelChoices() == [.qwen2B, .qwen4B, .apple])
    #expect(try options.folder() == URL.homeDirectory.appending(path: "Scans", directoryHint: .isDirectory))
    #expect(options.details == URL.homeDirectory.appending(path: "out.tsv"))
    #expect(options.modelsFolder.path() == "/tmp/m/")
    #expect(try options.qualities() == [.clean, .photo, .worn, .poor])
}

@Test func refusesWrongOptions() throws {
    #expect(throws: UsageError.self) { try Options(["--model", "4b"], allowed: ["--models"]) }
    #expect(throws: UsageError.self) { try Options(["--models"], allowed: ["--models"]) }
    #expect(throws: UsageError.self) { try Options(["Scans"], allowed: []) }
    for value in ["", "5b", "2b,5b", "photo,2b"] {
        let options = try Options(
            ["--models", value, "--quality", value, "--part", value, "--model", value, "--repeat", value],
            allowed: ["--models", "--quality", "--part", "--model", "--repeat"])
        #expect(throws: UsageError.self) { try options.modelChoices() }
        #expect(throws: UsageError.self) { try options.qualities() }
        #expect(throws: UsageError.self) { try options.part() }
        #expect(throws: UsageError.self) { try options.model() }
        #expect(throws: UsageError.self) { try options.runs() }
    }
    for path in ["/Users/geheim/Akte.pdf", "Akte.pdf"] {
        let error = #expect(throws: UsageError.self) { try Options([path], allowed: []) }
        #expect(error?.message.contains("Akte") == false)
    }
    let none = try Options([], allowed: [], takesFolder: true)
    #expect(throws: UsageError.self) { try none.folder() }
    #expect(throws: UsageError.self) { try none.modelChoices() }
    #expect(throws: UsageError.self) { try none.part() }
}

// MARK: Folders with documents

private final class Scans {
    let root = URL.temporaryDirectory.appending(path: "CommandTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(_ files: [String]) throws {
        for file in files {
            let url = root.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
    }

    func setFolders(_ json: String) throws { try Data(json.utf8).write(to: root.appending(path: "folders.json")) }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Test func takesTheExpectedFolderFromTheSubfolder() throws {
    let scans = try Scans([
        "Behörden/b.PDF", "Behörden/a.jpg", "_Review/c.heic", "Auto/notes.txt", "Auto/Alt/d.pdf", "loose.pdf", ".DS_Store",
        "Auto/.hidden.pdf",
    ])
    let (items, skipped) = try DocumentFolder.items(in: scans.root, folders: DocumentFolder.configuredFolders(in: scans.root).folders)
    #expect(items.map(\.name) == ["Behörden/a.jpg", "Behörden/b.PDF", "_Review/c.heic"])
    #expect(items.map(\.expectation.folders) == [["Behörden"], ["Behörden"], []])
    #expect(items.allSatisfy { $0.expectation.senders == nil && $0.expectation.dates == nil })
    #expect(skipped == 3)
}

@Test func refusesAnUnknownSubfolderWithoutNamingIt() throws {
    let scans = try Scans(["Auto/a.pdf", "Geheim/b.pdf"])
    let error = #expect(throws: UsageError.self) {
        try DocumentFolder.items(in: scans.root, folders: DocumentFolder.configuredFolders(in: scans.root).folders)
    }
    #expect(error?.message.hasPrefix("Subfolders with an unknown name: 1.") == true)
    #expect(error?.message.contains("Geheim") == false)
}

@Test func refusesAMissingFolder() {
    let folder = URL.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)", directoryHint: .isDirectory)
    #expect(throws: UsageError.self) { try DocumentFolder.items(in: folder, folders: []) }
}

@Test func readsTheFoldersFromAFile() throws {
    let scans = try Scans(["Garten/a.pdf"])
    let starter = try DocumentFolder.configuredFolders(in: scans.root)
    #expect(starter.folders.count == 9 && starter.areStarterFolders)
    try scans.setFolders("""
        [{"name": "Garten", "description": "Alles Grüne"}, {"name": "Steuer", "description": "", "subfolderPerYear": true}]
        """)
    let (folders, areStarterFolders) = try DocumentFolder.configuredFolders(in: scans.root)
    #expect(!areStarterFolders)
    #expect(folders.map(\.path) == ["Garten", "Steuer"])
    #expect(folders.map(\.details) == ["Alles Grüne", ""])
    #expect(folders.map(\.subfolderPerYear) == [false, true])
    #expect(try DocumentFolder.items(in: scans.root, folders: folders).items.count == 1)
    #expect(try DocumentFolder.items(in: scans.root, folders: folders).skipped == 0)

    for wrong in ["[]", "{}", #"[{"name": "Garten"}]"#] {
        try scans.setFolders(wrong)
        #expect(throws: UsageError.self) { try DocumentFolder.configuredFolders(in: scans.root) }
    }
}

/// Otherwise the documents would be measured against the wrong folders without a word.
@Test func stopsIfTheFoldersCannotBeRead() throws {
    let scans = try Scans(["Auto/a.pdf", "folders.json/x"])
    #expect(throws: UsageError.self) { try DocumentFolder.configuredFolders(in: scans.root) }
    let link = try Scans(["Auto/a.pdf"])
    try FileManager.default.createSymbolicLink(
        at: link.root.appending(path: "folders.json"), withDestinationURL: link.root.appending(path: "gone.json"))
    #expect(throws: UsageError.self) { try DocumentFolder.configuredFolders(in: link.root) }
}

@Test func takesTheExpectationFromTheInventedDocument() throws {
    let set = try EvaluationSet.load(.tuning)
    let document = try #require(set.documents.first { !$0.acceptedYears.isEmpty })
    let expectation = ExpectedFiling(document)
    #expect(expectation.folders == document.acceptedFolders)
    #expect(expectation.senders == document.acceptedSenders)
    #expect(expectation.dates == document.acceptedDates)
    #expect(expectation.years == document.acceptedYears)
}

// MARK: Files of the tool

@Test func neverOverwritesAFileWithDetails() throws {
    let scans = try Scans(["old.tsv"])
    #expect(throws: (any Error).self) { try DetailsFile(new: scans.root.appending(path: "old.tsv")) }
    #expect(try String(contentsOf: scans.root.appending(path: "old.tsv"), encoding: .utf8) == "x")

    let new = scans.root.appending(path: "new.tsv")
    let details = try DetailsFile(new: new)
    try details.append("a")
    try details.append("b")
    #expect(try String(contentsOf: new, encoding: .utf8) == "a\nb\n")
}

/// A run must not change the documents, not even their dates.
@Test func leavesTheDocumentsAlone() async throws {
    let scans = try Scans(["Auto/a.pdf", "Auto/b.jpg"])
    func state() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: scans.root.path()).sorted().map {
            let file = scans.root.appending(path: $0)
            let values = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
            let content = values.isDirectory == true ? "" : try Data(contentsOf: file).base64EncodedString()
            return "\($0) \(values.contentModificationDate!) \(content)"
        }
    }
    let before = try state()
    let folders = try DocumentFolder.configuredFolders(in: scans.root).folders
    let items = try DocumentFolder.items(in: scans.root, folders: folders).items
    let row = try await Evaluation(folders: folders, today: CalendarDate(iso: "2026-12-31")!)
        .measure(items, as: "scripted", with: ScriptedClassifier(answers: []), details: nil)
    #expect(row.results.map(\.verdict) == [.review, .review])
    #expect(row.results.compactMap(\.analysis?.reasons) == [[.damaged], [.damaged]])
    #expect(try state() == before)
}
