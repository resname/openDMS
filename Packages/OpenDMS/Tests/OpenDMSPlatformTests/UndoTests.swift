import Foundation
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// One document, filed from the inbox to `A`, and optionally corrected to `B`.
private struct Filed {
    let library = try! TestLibrary()
    let id: DocumentID
    let services: Services
    let before: [String: Int]
    var undo: UndoService { services.undo }

    init(isCorrected: Bool = false, subfolder: String? = nil) async throws {
        id = try await library.addDocument()
        services = library.services()
        before = library.checksums()
        _ = try await services.filer
            .move(id, to: library.a.id, subfolder: subfolder, name: "Name.pdf", kind: .filing, trigger: .user)
        if isCorrected {
            _ = try await services.filer
                .move(id, to: library.b.id, subfolder: nil, name: "Better.pdf", kind: .correction, trigger: .user)
        }
    }

    func undoNewest() async throws -> Document { try await undo.undo(try #require(try undo.undoableEntry(for: id)).id) }

    /// Nothing changed, neither on the disk nor in the index.
    func expectRefusal(_ entry: JournalID, _ error: FilingError, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let document = try library.store.document(id), entries = try library.store.journal(for: id), paths = library.paths()
        await #expect(throws: error, sourceLocation: sourceLocation) { try await undo.undo(entry) }
        #expect(try library.store.document(id) == document, sourceLocation: sourceLocation)
        #expect(try library.store.journal(for: id) == entries, sourceLocation: sourceLocation)
        #expect(library.paths() == paths, sourceLocation: sourceLocation)
        #expect(library.checksums() == before, sourceLocation: sourceLocation)
    }
}

@Test func undoesFromNewestToOldest() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library, undo = filed.undo
    let entries = try library.store.journal(for: filed.id), correction = entries[0], filing = entries[1]
    #expect(try undo.undoableEntry(for: filed.id) == correction)
    try await filed.expectRefusal(filing.id, .notUndoable)

    let inA = try await undo.undo(correction.id)
    #expect(inA.location == .folder(library.a.id, path: "Name.pdf") && inA.state == .filed)
    #expect(inA.folderID == library.a.id && inA.reasons.isEmpty && inA.filedAt != nil)
    try await filed.expectRefusal(correction.id, .notUndoable)
    #expect(try undo.undoableEntry(for: filed.id) == filing)

    let back = try await undo.undo(filing.id)
    #expect(back.location == .inbox(name: "Scan 1.pdf") && back.state == .review && back.reasons == [.returnedByUndo])
    #expect(back.folderID == nil && back.filedAt == nil)
    #expect(try undo.undoableEntry(for: filed.id) == nil)
    let journal = try library.store.journal(for: filed.id)
    #expect(journal.map(\.kind) == [.undo, .undo, .correction, .filing] && journal.allSatisfy { $0.state == .done })
    #expect(journal.map(\.undoes) == [filing.id, correction.id, nil, nil])
    for entry in journal { try await filed.expectRefusal(entry.id, .notUndoable) }
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

@Test func undoesANewFilingAfterAnUndo() async throws {
    let filed = try await Filed(), library = filed.library
    _ = try await filed.undoNewest()
    let again = try await filed.services.filer
        .move(filed.id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    #expect(again.state == .filed && again.filedAt != nil)
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1.pdf"))
    #expect(try filed.undo.undoableEntry(for: filed.id) == nil)
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

@Test func ignoresEntriesWithoutAMove() async throws {
    let filed = try await Filed(), library = filed.library
    library.files.failNextMoves(.noSpace, .notLocal)
    for _ in 1...2 {
        _ = try? await filed.services.filer
            .move(filed.id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .correction, trigger: .user)
    }
    let entries = try library.store.journal(for: filed.id)
    #expect(entries.map(\.state) == [.notMoved, .failed, .done])
    for entry in entries.prefix(2) { try await filed.expectRefusal(entry.id, .notUndoable) }
    // A failed undo does not count as an undo either.
    library.files.failNextMoves(.noSpace)
    await #expect(throws: FilingError.store(.noSpace)) { try await filed.undo.undo(entries[2].id) }
    #expect(try filed.undo.undoableEntry(for: filed.id) == entries[2])
    #expect(try await filed.undoNewest().state == .review)
    #expect(library.checksums() == filed.before)
}

@Test func givesATakenOldNameASuffix() async throws {
    let filed = try await Filed(), library = filed.library
    try library.addFile("_Inbox/Scan 1.pdf")
    let before = library.checksums()
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1 (2).pdf"))
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == before)
}

@Test func createsTheYearAgainButNotTheFolder() async throws {
    let filed = try await Filed(isCorrected: true, subfolder: "2025"), library = filed.library
    let correction = try #require(try filed.undo.undoableEntry(for: filed.id))
    try library.moveByHand("A", to: "Away")
    try await filed.expectRefusal(correction.id, .folderMissing(library.a.id))
    try library.addFolder("A")
    #expect(try await filed.undoNewest().location == .folder(library.a.id, path: "2025/Name.pdf"))
    #expect(library.paths() == ["A/2025/Name.pdf"])
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The folder has another name by now, and it does not matter.
@Test func undoesAfterAFolderRename() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    _ = try await filed.services.filer.renameFolder(library.a.id, to: "C")
    #expect(try await filed.undoNewest().location == .folder(library.a.id, path: "Name.pdf"))
    #expect(library.paths() == ["C/Name.pdf"])
    #expect(library.checksums() == filed.before)
}

@Test func findsAFileMovedByHand() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    try library.addFolder("Other")
    try library.addFolder("Other/deeper")
    try library.moveByHand("B/Better.pdf", to: "Other/deeper/renamed.pdf")
    // Something else has the old name now.
    try library.addFile("B/Better.pdf")
    let before = library.checksums()
    #expect(try await filed.undoNewest().location == .folder(library.a.id, path: "Name.pdf"))
    #expect(try library.store.journal(for: filed.id).first?.source == .library(path: "Other/deeper/renamed.pdf"))
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1.pdf"))
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == before)
}

/// iCloud or a copy can give the same content another file ID.
private func replaceByCopy(_ library: TestLibrary, _ path: String, at target: String) throws {
    let file = library.url.appending(path: path), data = try Data(contentsOf: file)
    try data.write(to: library.url.appending(path: target), options: .withoutOverwriting)
    try FileManager.default.removeItem(at: file)
}

@Test func findsAFileByItsContent() async throws {
    let filed = try await Filed(), library = filed.library
    try replaceByCopy(library, "A/Name.pdf", at: "B/copy.pdf")
    let content = try Data(contentsOf: library.url.appending(path: "B/copy.pdf"))
    try library.addFile("B/a same size.pdf", String(repeating: "x", count: content.count))
    let before = library.checksums()
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1.pdf"))
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "B/a same size.pdf"])
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == before)
}

/// "Not found" would be wrong: any of the files that another app keeps can be the document.
@Test func triesAgainLaterIfAFileCannotBeCompared() async throws {
    let filed = try await Filed(), library = filed.library
    try replaceByCopy(library, "A/Name.pdf", at: "B/copy.pdf")
    let size = try Data(contentsOf: library.url.appending(path: "B/copy.pdf")).count
    try library.addFile("B/stranger.pdf", String(repeating: "x", count: size))
    let before = library.checksums(), paths = library.paths()
    let entry = try #require(try filed.undo.undoableEntry(for: filed.id)), document = try library.store.document(filed.id)
    library.files.state.withLock { $0.held = ["copy.pdf"] }
    await #expect(throws: FilingError.store(.notLocal)) { try await filed.undo.undo(entry.id) }
    #expect(try library.store.document(filed.id) == document)
    #expect(try library.store.journal(for: filed.id) == [entry])
    #expect(library.paths() == paths && library.checksums() == before)
    // A stranger does not matter as soon as the document is found.
    library.files.state.withLock { $0.held = ["stranger.pdf"] }
    #expect(try await filed.undo.undo(entry.id).location == .inbox(name: "Scan 1.pdf"))
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "B/stranger.pdf"] && library.checksums() == before)
}

@Test(arguments: [false, true], [false, true])
func undoesAfterAnEdit(atomically: Bool, isCorrected: Bool) async throws {
    let filed = try await Filed(isCorrected: isCorrected), library = filed.library
    let path = isCorrected ? "B/Better.pdf" : "A/Name.pdf"
    // A copy of the old content must not be mistaken for the document.
    let old = try Data(contentsOf: library.url.appending(path: path))
    try library.addFile("A/backup.pdf", String(decoding: old, as: UTF8.self))
    try library.edit(path, atomically: atomically)
    let before = library.checksums()
    if isCorrected { #expect(try await filed.undoNewest().location == .folder(library.a.id, path: "Name.pdf")) }
    let back = try await filed.undoNewest()
    #expect(back.location == .inbox(name: "Scan 1.pdf") && back.reasons == [.returnedByUndo])
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/backup.pdf"])
    let entry = try #require(try library.store.journal(for: filed.id).first)
    #expect(entry.sha256 == back.sha256 && entry.size == back.size && entry.fileID == back.fileID)
    try library.expectConsistentIndex(library.store, [filed.id])
    // Read again after the undo, so it can be filed again.
    _ = try await filed.services.filer
        .move(filed.id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    #expect(library.checksums() == before)
}

@Test func findsAnEditedFileMovedByHand() async throws {
    let filed = try await Filed(), library = filed.library
    try library.edit("A/Name.pdf", atomically: false)
    try library.moveByHand("A/Name.pdf", to: "B/elsewhere.pdf")
    try library.addFile("A/Name.pdf")
    let before = library.checksums()
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1.pdf"))
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == before)
}

/// Another document has the place now, and its file has other content.
@Test func leavesTheFileOfAnotherDocumentAtTheOldPlace() async throws {
    let filed = try await Filed(), library = filed.library
    let entry = try #require(try filed.undo.undoableEntry(for: filed.id))
    try FileManager.default.removeItem(at: library.url.appending(path: "A/Name.pdf"))
    let other = try await library.addDocument(at: .folder(library.a.id, path: "Name.pdf"), state: .filed)
    for isEdited in [false, true] {
        // With a new file ID, only the place says whose it is.
        if isEdited { try library.edit("A/Name.pdf", atomically: true) }
        let before = library.checksums()
        await #expect(throws: FilingError.fileNotFound) { try await filed.undo.undo(entry.id) }
        #expect(try library.store.document(other)?.location == .folder(library.a.id, path: "Name.pdf"))
        #expect(library.paths() == ["A/Name.pdf"])
        #expect(library.checksums() == before)
    }
}

/// Two documents with the same content, and the file of one is gone.
@Test func neverTakesTheFileOfAnotherDocument() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(content: "same")
    _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    let entry = try #require(try services.undo.undoableEntry(for: id))
    let other = try await library.addDocument(at: .folder(library.b.id, path: "other.pdf"), content: "same", state: .filed)
    try FileManager.default.removeItem(at: library.url.appending(path: "A/Name.pdf"))
    let before = library.checksums()
    await #expect(throws: FilingError.fileNotFound) { try await services.undo.undo(entry.id) }
    // Nor is there anything to wait for if another app keeps it.
    library.files.state.withLock { $0.held = ["other.pdf"] }
    await #expect(throws: FilingError.fileNotFound) { try await services.undo.undo(entry.id) }
    library.files.state.withLock { $0.held = [] }
    // Not even if iCloud gave that file a new ID.
    try replaceByCopy(library, "B/other.pdf", at: "B/temporary.pdf")
    try library.moveByHand("B/temporary.pdf", to: "B/other.pdf")
    await #expect(throws: FilingError.fileNotFound) { try await services.undo.undo(entry.id) }
    #expect(try library.store.document(other)?.location == .folder(library.b.id, path: "other.pdf"))
    #expect(library.paths() == ["B/other.pdf"])
    #expect(library.checksums() == before)
}

/// The other document was moved by hand, so only its file ID says whose file it is.
@Test func recognizesTheMovedFileOfAnotherDocument() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(content: "same")
    _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    _ = try await library.addDocument(at: .folder(library.b.id, path: "other.pdf"), content: "same", state: .filed)
    try FileManager.default.removeItem(at: library.url.appending(path: "A/Name.pdf"))
    try library.moveByHand("B/other.pdf", to: "B/moved.pdf")
    let before = library.checksums(), entry = try #require(try services.undo.undoableEntry(for: id))
    await #expect(throws: FilingError.fileNotFound) { try await services.undo.undo(entry.id) }
    #expect(library.paths() == ["B/moved.pdf"])
    #expect(library.checksums() == before)
}

@Test func changesNothingIfTheFileIsNotFound() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument()
    _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try FileManager.default.moveItem(at: library.url.appending(path: "A/Name.pdf"), to: library.root.appending(path: "x"))
    let before = library.checksums(), document = try library.store.document(id)
    let entry = try #require(try services.undo.undoableEntry(for: id))
    await #expect(throws: FilingError.fileNotFound) { try await services.undo.undo(entry.id) }
    #expect(try library.store.document(id) == document)
    #expect(try library.store.journal(for: id) == [entry])
    await #expect(throws: FilingError.notUndoable) { try await services.undo.undo(JournalID()) }
    #expect(library.checksums() == before)
}

@Test func asksForTheDownloadBeforeAnUndo() async throws {
    let filed = try await Filed(), library = filed.library
    let entry = try #require(try filed.undo.undoableEntry(for: filed.id))
    try library.moveByHand("A/Name.pdf", to: "B/x.pdf")
    try library.files.makePlaceholder(library.url.appending(path: "B/x.pdf"))
    try await filed.expectRefusal(entry.id, .store(.notLocal))
    #expect(library.files.state.withLock { $0.downloads.map(\.lastPathComponent) } == ["x.pdf"])
}

/// Placeholders with the right size could be anything.
@Test func searchesContentOnlyInDownloadedFiles() async throws {
    let filed = try await Filed(), library = filed.library
    let entry = try #require(try filed.undo.undoableEntry(for: filed.id))
    try replaceByCopy(library, "A/Name.pdf", at: "B/copy.pdf")
    try library.files.makePlaceholder(library.url.appending(path: "B/copy.pdf"))
    try await filed.expectRefusal(entry.id, .fileNotFound)
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
}

@Test func refusesAnUndoAfterAnInterruptedMove() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    let store = PoweredStore(base: library.store, power: Power(), refusedState: .done)
    let entry = try #require(try filed.undo.undoableEntry(for: filed.id))
    await #expect(throws: Power.Cut.self) { try await library.services(store: store).undo.undo(entry.id) }
    let planned = try #require(try library.store.plannedEntries().first)
    try await filed.expectRefusal(entry.id, .unfinished(planned.id))
}

// MARK: Places that changed

private func folder(_ path: String) -> Folder {
    Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: true)
}

/// The document lay in a folder that was configured only later, and then renamed.
@Test(arguments: [["X"], ["X", "Y"], ["X", "Other"], ["Other 2", "Other", "Z"]])
func returnsIntoARenamedFolder(names: [String]) async throws {
    let library = try TestLibrary(), services = library.services()
    try library.addFolder("Other")
    try library.addFolder("Other/deeper")
    let id = try await library.addDocument(at: .library(path: "Other/deeper/Name.pdf"), state: .filed)
    let before = library.checksums()
    _ = try await services.filer.move(id, to: library.b.id, subfolder: nil, name: "x.pdf", kind: .correction, trigger: .user)
    let entry = try #require(try services.undo.undoableEntry(for: id)), other = folder("Other")
    try library.store.save(other)
    for name in names { _ = try await services.filer.renameFolder(other.id, to: name) }
    #expect(try await services.undo.undo(entry.id).location == .folder(other.id, path: "deeper/Name.pdf"))
    #expect(library.paths() == ["\(names.last!)/deeper/Name.pdf"])
    #expect(try library.store.journal(for: id).last == entry)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// `N` was a plain subfolder of `A` when the document was filed. Both are renamed in turns,
/// and some renames are taken back.
@Test func returnsIntoARenamedSubfolder() async throws {
    let filed = try await Filed(isCorrected: true, subfolder: "N"), library = filed.library, filer = filed.services.filer
    let nested = folder("A/N")
    try library.store.save(nested)
    func undoRename() async throws {
        let entry = try #require(try library.store.journal(before: nil, limit: 1).first)
        _ = try await filed.undo.undoFolderRename(entry.id)
    }
    _ = try await filer.renameFolder(nested.id, to: "M")
    _ = try await filer.renameFolder(library.a.id, to: "C")
    _ = try await filer.renameFolder(nested.id, to: "O")
    _ = try await filer.renameFolder(nested.id, to: "P")
    try await undoRename()
    // The old name of the outer folder goes to another one, which must not matter.
    _ = try await filer.renameFolder(library.b.id, to: "A")
    #expect(try await filed.undoNewest().location == .folder(nested.id, path: "Name.pdf"))
    #expect(library.paths() == ["C/O/Name.pdf"])
    #expect(try await filed.undoNewest().location == .inbox(name: "Scan 1.pdf"))
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// A rename that did not happen must not count.
@Test func ignoresAFailedFolderRename() async throws {
    let filed = try await Filed(isCorrected: true, subfolder: "N"), library = filed.library
    let nested = folder("A/N")
    try library.store.save(nested)
    library.files.failNextMoves(.noSpace)
    _ = try? await filed.services.filer.renameFolder(nested.id, to: "M")
    #expect(try await filed.undoNewest().location == .folder(nested.id, path: "Name.pdf"))
    #expect(library.paths() == ["A/N/Name.pdf"])
    #expect(library.checksums() == filed.before)
}

/// The user configured a folder, took it out of the list and deleted it. It is an ordinary
/// missing folder then.
@Test(arguments: ["A/2025", "Extra"], [false, true])
func createsAFolderAgainThatIsNotInTheListAnymore(path: String, wasConfiguredBefore: Bool) async throws {
    let library = try TestLibrary(), services = library.services(), id = try await library.addDocument()
    let before = library.checksums()
    try library.addFolder(path)
    var extra = folder(path)
    if wasConfiguredBefore {
        try library.store.save(extra)
        _ = try await services.filer
            .move(id, to: extra.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    } else {
        // As if it had been filed there by hand.
        try library.moveByHand("_Inbox/Scan 1.pdf", to: "\(path)/Name.pdf")
        var document = try #require(try library.store.document(id))
        document.location = path == "Extra" ? .library(path: "Extra/Name.pdf") : .folder(library.a.id, path: "2025/Name.pdf")
        document.state = .filed
        try library.store.save(document)
        try library.store.save(extra)
    }
    _ = try await services.filer
        .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
    let entry = try #require(try services.undo.undoableEntry(for: id))
    try FileManager.default.removeItem(at: library.url.appending(path: path))
    // As long as it is in the list, the user has to say where it is.
    await #expect(throws: FilingError.folderMissing(extra.id)) { try await services.undo.undo(entry.id) }
    extra.isActive = false
    try library.store.save(extra)
    let back = try await services.undo.undo(entry.id)
    #expect(back.location == (path == "Extra" ? .library(path: "Extra/Name.pdf") : .folder(library.a.id, path: "2025/Name.pdf")))
    #expect(library.paths() == ["\(path)/Name.pdf"])
    let file = try #require(library.roots.url(for: back.location, folders: try library.store.folders()))
    #expect(try library.files.entry(at: file)?.fileID == back.fileID && library.store.plannedEntries().isEmpty)
    #expect(library.checksums() == before)
}

/// Taken out of the list, but still there: nothing changes.
@Test func returnsIntoAnInactiveFolder() async throws {
    let filed = try await Filed(isCorrected: true), library = filed.library
    var inactive = try #require(try library.store.folders().first)
    inactive.isActive = false
    try library.store.save(inactive)
    #expect(try await filed.undoNewest().location == .folder(library.a.id, path: "Name.pdf"))
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

@Test func createsAnUnconfiguredFolderAgain() async throws {
    let library = try TestLibrary(), services = library.services()
    try library.addFolder("Other")
    try library.addFolder("Other/deeper")
    let id = try await library.addDocument(at: .library(path: "Other/deeper/Name.pdf"), state: .filed)
    let before = library.checksums()
    _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .correction, trigger: .user)
    let entry = try #require(try services.undo.undoableEntry(for: id))
    try library.moveByHand("Other", to: "Away")
    // A link could lead out of the library.
    let link = library.url.appending(path: "Other")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: library.root)
    await #expect(throws: FilingError.nameTaken) { try await services.undo.undo(entry.id) }
    #expect(library.paths() == ["A/x.pdf"])
    #expect(!FileManager.default.fileExists(atPath: library.root.appending(path: "deeper").path()))
    try FileManager.default.removeItem(at: link)
    #expect(try await services.undo.undo(entry.id).location == .library(path: "Other/deeper/Name.pdf"))
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Folders

@Test func undoesFolderRenames() async throws {
    let filed = try await Filed(), library = filed.library, filer = filed.services.filer
    _ = try await filer.renameFolder(library.a.id, to: "C")
    _ = try await filer.renameFolder(library.b.id, to: "Unrelated")
    _ = try await filer.renameFolder(library.a.id, to: "D")
    let renames = try library.store.journal(before: nil, limit: 99).filter { $0.folderID == library.a.id }
    #expect(renames.count == 2)
    await #expect(throws: FilingError.notUndoable) { try await filed.undo.undoFolderRename(renames[1].id) }
    #expect(try await filed.undo.undoFolderRename(renames[0].id).path == "C")
    await #expect(throws: FilingError.notUndoable) { try await filed.undo.undoFolderRename(renames[0].id) }
    let newest = try #require(try library.store.journal(before: nil, limit: 1).first)
    #expect(newest.kind == .undo && newest.undoes == renames[0].id && newest.documentID == nil)
    #expect(try await filed.undo.undoFolderRename(renames[1].id).path == "A")
    #expect(library.paths() == ["A/Name.pdf"])
    // The two kinds of undo do not mix.
    await #expect(throws: FilingError.notUndoable) { try await filed.undo.undo(renames[1].id) }
    let filing = try #require(try filed.undo.undoableEntry(for: filed.id))
    await #expect(throws: FilingError.notUndoable) { try await filed.undo.undoFolderRename(filing.id) }
    try library.expectConsistentIndex(library.store, [filed.id])
    #expect(library.checksums() == filed.before)
}

/// The folder around it was renamed later, so the old path as a whole does not exist.
@Test func undoesTheRenameOfANestedFolder() async throws {
    let library = try TestLibrary(), services = library.services()
    try library.addFolder("A/N")
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try library.store.save(nested)
    let id = try await library.addDocument(at: .folder(nested.id, path: "x.pdf"), state: .filed), before = library.checksums()
    _ = try await services.filer.renameFolder(nested.id, to: "M")
    let entry = try #require(try library.store.journal(before: nil, limit: 1).first)
    _ = try await services.filer.renameFolder(library.a.id, to: "C")
    #expect(try await services.undo.undoFolderRename(entry.id).path == "C/N")
    #expect(library.paths() == ["C/N/x.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func leavesTheFolderIfItsOldNameIsTaken() async throws {
    let library = try TestLibrary(), services = library.services()
    _ = try await services.filer.renameFolder(library.a.id, to: "C")
    try library.addFolder("A")
    let before = library.checksums(), entry = try #require(try library.store.journal(before: nil, limit: 1).first)
    await #expect(throws: FilingError.nameTaken) { try await services.undo.undoFolderRename(entry.id) }
    #expect(try library.store.folders().first?.path == "C")
    try library.expectConsistentIndex(library.store, [])
    #expect(library.checksums() == before)
}
