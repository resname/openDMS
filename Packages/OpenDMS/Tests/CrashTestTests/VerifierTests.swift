import Foundation
import OpenDMSCore
import OpenDMSPlatform
import Testing
@testable import opendms_crashtest

/// The crash test is worth only what its verifier notices.
@Test(arguments: [1, 2] as [UInt64])
func acceptsAnUntouchedFolder(seed: UInt64) throws {
    let test = try CrashFolder(seed: seed)
    #expect(try test.verify(.afterRecovery(outcomes: [])).isClean)
    #expect(try test.verify(.afterKill).isClean)
    #expect(try test.verify(.afterUndoingAll).isClean)
}

@Test func reportsAMissingFile() throws {
    for path in ["Library/_Inbox/Scan 1.pdf", "Library/.hidden.pdf", "Outside/.hidden"] {
        let test = try CrashFolder()
        try FileManager.default.removeItem(at: test.url(path))
        for moment in [Verifier.Moment.afterKill, .afterRecovery(outcomes: [])] {
            #expect(try test.verify(moment).lost == 1, "\(path)")
        }
    }
}

@Test func reportsASecondCopy() throws {
    for path in ["Library/Car/Scan 1.pdf", "Library/.cache/Scan 1.pdf", "Database/Scan 1.pdf", "Outside/Scan 1.pdf"] {
        let test = try CrashFolder()
        try FileManager.default.copyItem(at: test.url("Library/_Inbox/Scan 1.pdf"), to: test.url(path))
        #expect(try test.verify(.afterRecovery(outcomes: [])).duplicated == 1, "\(path)")
    }
}

@Test func reportsAChangedFile() throws {
    let test = try CrashFolder(), file = test.url("Library/_Inbox/Scan 1.pdf")
    var content = try Data(contentsOf: file)
    content[100] ^= 1
    try content.write(to: file)
    let findings = try test.verify(.afterRecovery(outcomes: []))
    #expect(findings.lost == 1)
    #expect(findings.problems.contains("additional file: Library/_Inbox/Scan 1.pdf"))
}

/// The checksum alone would not tell.
@Test func reportsACopyInPlaceOfTheOriginal() throws {
    let test = try CrashFolder(), file = test.url("Library/_Inbox/Scan 1.pdf")
    try Data(contentsOf: file).write(to: file, options: .atomic)
    #expect(try test.verify(.afterRecovery(outcomes: [])).problems.contains("replaced by a copy: Library/_Inbox/Scan 1.pdf"))
}

@Test func reportsAFileAtTheWrongPlace() throws {
    let test = try CrashFolder()
    try test.moveFile("Library/_Inbox/Scan 1.pdf", "Library/Car/Scan 1.pdf")
    for moment in [Verifier.Moment.afterKill, .afterRecovery(outcomes: [])] {
        let findings = try test.verify(moment)
        #expect((findings.lost, findings.duplicated) == (0, 0))
        #expect(findings.problems.contains("nobody knows Library/Car/Scan 1.pdf"))
    }
}

/// Only `Taxes` has them.
@Test func acceptsYearFoldersOnlyWhereTheyBelong() throws {
    let test = try CrashFolder()
    try FileManager.default.createDirectory(at: test.url("Library/Taxes/2026"), withIntermediateDirectories: false)
    #expect(try test.verify(.afterRecovery(outcomes: [])).isClean)
    try FileManager.default.createDirectory(at: test.url("Library/Car/2026"), withIntermediateDirectories: false)
    #expect(try test.verify(.afterRecovery(outcomes: [])).problems == ["nobody knows Library/Car/2026"])
}

@Test func reportsAnOpenEntry() throws {
    let test = try CrashFolder()
    let entry = try test.plan(to: "Car", "Letter.pdf")
    #expect(try test.verify(.afterKill).isClean)
    #expect(test.verifier.hasOpenEntries)
    #expect(try test.verify(.afterRecovery(outcomes: ["repeated:\(entry.id.rawValue)"])).unresolved == 1)
}

// MARK: Recovery

@Test(arguments: [
    ("Car", "Letter.pdf", true), ("Car", "Letter (2).pdf", true), ("Work", "Letter.pdf", false),
    ("Car", "Another.pdf", false), ("Car", "letter.pdf", false),
])
func comparesTheRepeatedMove(folder: String, name: String, isRight: Bool) throws {
    let test = try CrashFolder(), old = try test.plan(to: "Car", "Letter.pdf")
    #expect(try test.verify(.afterKill).isClean)
    try test.carryOut(try test.plan(to: folder, name))
    try test.store.finish(old.id, state: .notMoved, document: nil, folder: nil)
    #expect(try test.verify(.afterRecovery(outcomes: ["repeated:\(old.id.rawValue)"])).isClean == isRight)
}

@Test func comparesTheOutcomes() throws {
    func findings(_ outcomes: (JournalEntry) -> [String]) throws -> Verifier.Findings {
        let test = try CrashFolder(), entry = try test.plan(to: "Car", "Letter.pdf")
        try test.moveFile("Library/_Inbox/Scan 1.pdf", "Library/Car/Letter.pdf")
        #expect(try test.verify(.afterKill).isClean)
        try test.finish(entry)
        return try test.verify(.afterRecovery(outcomes: outcomes(entry)))
    }
    #expect(try findings { ["completed:\($0.id.rawValue)"] }.isClean)
    #expect(try !findings { _ in [] }.isClean)
    #expect(try !findings { ["repeated:\($0.id.rawValue)"] }.isClean)
    #expect(try !findings { ["completed:\($0.id.rawValue)", "completed:\($0.id.rawValue)"] }.isClean)
    #expect(try !findings { ["completed:\($0.id.rawValue)", "completed:\(UUID())"] }.isClean)
}

/// The run that was killed settled the entry, so the next one has nothing to report. What it
/// did must still be right.
@Test(arguments: [("Car", true), ("Work", false)])
func remembersWhatAKilledRecoveryHadToDo(folder: String, isRight: Bool) throws {
    let test = try CrashFolder(), old = try test.plan(to: "Car", "Letter.pdf")
    #expect(try test.verify(.afterKill).isClean)
    try test.carryOut(try test.plan(to: folder, "Letter.pdf"))
    try test.store.finish(old.id, state: .notMoved, document: nil, folder: nil)
    #expect(try test.verify(.afterKill).isClean)
    #expect(!test.verifier.hasOpenEntries)
    #expect(try test.verify(.afterRecovery(outcomes: [])).isClean == isRight)
}

// MARK: Undo

/// Also for an undo that was killed before it moved anything.
@Test(arguments: [("Scan 1.pdf", true), ("Scan 1 (2).pdf", true), ("Scan 2 (2).pdf", false)], [false, true])
func comparesTheTargetOfAnUndo(target: (name: String, isRight: Bool), isOpen: Bool) throws {
    let test = try CrashFolder(), filing = try test.plan(to: "Car", "Letter.pdf")
    try test.carryOut(filing)
    let undo = try test.plan(.inbox(name: target.name), kind: .undo, undoes: filing.id)
    if !isOpen { try test.carryOut(undo) }
    #expect(try test.verify(isOpen ? .afterKill : .afterRecovery(outcomes: [])).isClean == target.isRight)
}

@Test func knowsTheSuffixOfATakenName() {
    #expect(Suffix.isSame("2025/A.pdf", orNumbered: "2025/A.pdf"))
    #expect(Suffix.isSame("2025/A (12).pdf", orNumbered: "2025/A.pdf"))
    #expect(Suffix.isSame("A (2) (3).pdf", orNumbered: "A (2).pdf"))
    for wrong in ["A.pdf", "A (3).pdf", "2026/A (2).pdf", "B (2).pdf"] {
        #expect(!Suffix.isSame(wrong, orNumbered: "A (2).pdf"), "\(wrong)")
    }
    #expect(!Suffix.isSame("A (1).pdf", orNumbered: "A.pdf"))
}

// MARK: Worker

@Test func refusesAFolderThatIsNotItsOwn() throws {
    let test = try CrashFolder(), library = test.url("Library")
    #expect(try TestFolder(library: library.path(percentEncoded: false)).inboxName == "Library/_Inbox")
    #expect(throws: UsageError.self) { try TestFolder(library: test.url("Outside").path(percentEncoded: false)) }
    // A copy of the marker does not help.
    let marker = ".opendms-crashtest"
    try FileManager.default.copyItem(at: library.appending(path: marker), to: test.url("Outside/\(marker)"))
    #expect(throws: UsageError.self) { try TestFolder(library: test.url("Outside").path(percentEncoded: false)) }
}

// MARK: Support

/// A small test folder. The tests play the part of the app in it, right or wrong.
private final class CrashFolder {
    struct Missing: Error {}

    let folder: TestFolder
    let store: SQLiteStore
    var verifier: Verifier
    private var roots: Roots { Roots(library: folder.library, inbox: folder.inbox) }

    init(seed: UInt64 = 1) throws {
        folder = TestFolder(seed: seed)
        try folder.create(documents: 2, seed: seed)
        store = try SQLiteStore(url: folder.database)
        verifier = try Verifier(folder: folder)
    }

    deinit { try? FileManager.default.removeItem(at: folder.root) }

    func url(_ path: String) -> URL { folder.root.appending(path: path) }
    func verify(_ moment: Verifier.Moment) throws -> Verifier.Findings { try verifier.verify(moment) }
    func moveFile(_ path: String, _ target: String) throws { try FileManager.default.moveItem(at: url(path), to: url(target)) }

    /// `Scan 1.pdf`, which the user confirms.
    private func document() throws -> Document {
        guard let document = try store.documents(in: Set(DocumentState.allCases)).first else { throw Missing() }
        return document
    }

    func plan(to path: String, _ name: String) throws -> JournalEntry {
        guard let target = try store.folders().first(where: { $0.path == path }) else { throw Missing() }
        return try plan(.folder(target.id, path: name))
    }

    func plan(_ target: Location, kind: JournalEntry.Kind = .filing, undoes: JournalID? = nil) throws -> JournalEntry {
        let document = try document()
        return try store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: document.id, folderID: nil,
            source: document.location, target: target, fileID: document.fileID, size: document.size, sha256: document.sha256,
            undoes: undoes, state: .planned, createdAt: Date(), finishedAt: nil))
    }

    /// Moves the file as well.
    func carryOut(_ entry: JournalEntry) throws {
        let folders = try store.folders()
        guard let source = roots.url(for: entry.source, folders: folders), let target = roots.url(for: entry.target, folders: folders)
        else { throw Missing() }
        try FileManager.default.moveItem(at: source, to: target)
        try finish(entry)
    }

    func finish(_ entry: JournalEntry) throws {
        var document = try document()
        document.location = entry.target
        document.state = entry.target.isInInbox ? .review : .filed
        try store.finish(entry.id, state: .done, document: document, folder: nil)
    }
}
