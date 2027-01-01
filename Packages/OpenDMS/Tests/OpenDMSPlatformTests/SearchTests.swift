import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// What happens if the file at the indexed place is not the one the index knows, so that the
// file has to be searched.

private func folder(_ path: String, isActive: Bool = true) -> Folder {
    Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: isActive)
}

private func file(_ id: DocumentID, in library: TestLibrary, files: (any FileStore)? = nil) async throws {
    _ = try await library.services(files: files).filer
        .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
}

private func undo(_ id: DocumentID, in library: TestLibrary, files: (any FileStore)? = nil) async throws {
    let undo = library.services(files: files).undo
    _ = try await undo.undo(try #require(try undo.undoableEntry(for: id)).id)
}

/// Filed as `A/Name.pdf`, moved by hand to another place in the library, and a stranger has
/// the old place.
private func libraryWithAStranger(movedTo path: String) async throws -> (TestLibrary, DocumentID) {
    let library = try TestLibrary(), id = try await library.addDocument()
    _ = try await library.services().filer
        .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try library.moveByHand("A/Name.pdf", to: path)
    try library.addFile("A/Name.pdf", "stranger")
    return (library, id)
}

// MARK: Places without a location

/// Nothing in the index can describe a subfolder of an inbox that is outside the library.
@Test(arguments: [false, true]) func findsTheFileInASubfolderOfAnOutsideInbox(isFiled: Bool) async throws {
    let library = try TestLibrary(inboxInside: false), id = try await library.addDocument(content: "same")
    if isFiled {
        _ = try await library.services().filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    let place = isFiled ? library.url.appending(path: "A/Name.pdf") : library.inbox.appending(path: "Scan 1.pdf")
    let sub = library.inbox.appending(path: "sub")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
    try FileManager.default.moveItem(at: place, to: sub.appending(path: "kept.pdf"))
    try Data("same".utf8).write(to: place)
    let before = library.checksums(), paths = library.paths()
    await #expect(throws: FilingError.sourceMissing) { try await file(id, in: library) }
    if isFiled { await #expect(throws: FilingError.fileNotFound) { try await undo(id, in: library) } }
    if !isFiled {
        let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
        guard case .neitherFound(entry.id, _, _) = try #require(try await library.services().recovery.run().first)
        else { Issue.record(); return }
    }
    #expect(library.paths() == paths)
    #expect(library.checksums() == before)
}

// MARK: Library or inbox disappear

/// The disk is unplugged while recovery searches the first or a later folder.
@Test(arguments: ["library", "_Inbox"], ["library", "_Inbox", "B"])
func neverCallsADocumentMissingWithoutTheDisk(vanishing: String, before listed: String) async throws {
    let library = try TestLibrary(inboxInside: false), id = try await library.addDocument()
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    let original = library.inbox.appending(path: "Scan 1.pdf"), kept = library.root.appending(path: "database/kept")
    try FileManager.default.moveItem(at: original, to: kept)
    let document = try library.store.document(id)
    let root = library.root.appending(path: vanishing), away = library.root.appending(path: "away")
    // Before it starts, recovery looks once into library and inbox.
    let looksLeft = Mutex(listed == "B" ? 0 : 1)
    let files = TestFiles(beforeList: { url in
        guard url.lastPathComponent == listed else { return }
        let isSearch = looksLeft.withLock { $0 -= 1; return $0 < 0 }
        if isSearch { try? FileManager.default.moveItem(at: root, to: away) }
    })
    let outcomes = try? await library.services(files: files).recovery.run()
    #expect(outcomes == [])
    #expect(try library.store.plannedEntries() == [entry])
    #expect(try library.store.document(id) == document)

    try FileManager.default.moveItem(at: away, to: root)
    try FileManager.default.moveItem(at: kept, to: original)
    let before = library.checksums()
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The document is in the inbox, which disappears just before it is searched.
@Test func neverMovesAStrangerWithoutTheInbox() async throws {
    let library = try TestLibrary(inboxInside: false), id = try await library.addDocument()
    _ = try await library.services().filer
        .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try library.moveByHand("A/Name.pdf", to: "../_Inbox/kept.pdf")
    try library.addFile("A/Name.pdf", "stranger")
    let before = library.checksums(), paths = library.paths(), away = library.root.appending(path: "away")
    let files = TestFiles(beforeList: { url in
        if url.lastPathComponent == "_Inbox" { try? FileManager.default.moveItem(at: library.inbox, to: away) }
    })
    for attempt in [file, undo] {
        await #expect(throws: FilingError.store(.notFound)) { try await attempt(id, library, files) }
        try FileManager.default.moveItem(at: away, to: library.inbox)
    }
    #expect(library.paths() == paths)
    #expect(try library.store.plannedEntries().isEmpty)
    #expect(library.checksums() == before)
}

/// A folder is not searched, but the same must hold.
@Test func neverCallsAFolderMissingWithoutTheDisk() async throws {
    let library = try TestLibrary(inboxInside: false)
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let item = try #require(try library.files.entry(at: library.url.appending(path: "A")))
    let entry = try library.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "A"), target: .library(path: "C"), fileID: item.fileID, size: 0, sha256: nil,
        undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
    let before = library.checksums(), away = library.root.appending(path: "away")
    let files = TestFiles(beforeEntry: { url in
        if url.lastPathComponent == "A" { try? FileManager.default.moveItem(at: library.url, to: away) }
    })
    #expect(try await library.services(files: files).recovery.run() == [])
    #expect(try library.store.plannedEntries() == [entry])
    try FileManager.default.moveItem(at: away, to: library.url)
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The disk is unplugged when recovery repeats the move.
@Test(arguments: ["library", "_Inbox"]) func repeatsTheMoveWhenTheDiskIsBack(vanishing: String) async throws {
    let library = try TestLibrary(inboxInside: false), id = try await library.addDocument()
    let before = library.checksums()
    _ = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    let document = try library.store.document(id)
    let root = library.root.appending(path: vanishing), away = library.root.appending(path: "away")
    let files = TestFiles(beforeMove: { _, _ in try FileManager.default.moveItem(at: root, to: away) })
    #expect(try await library.services(files: files).recovery.run() == [])
    #expect(try !library.store.plannedEntries().isEmpty)
    #expect(try library.store.document(id) == document)
    try FileManager.default.moveItem(at: away, to: root)
    _ = try await library.services().recovery.run()
    #expect(library.paths() == ["A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Without access to the whole library, everything would look as if it were missing. The
/// caller learns why nothing was done.
@Test(arguments: ["library", "_Inbox"]) func waitsForAccessToLibraryAndInbox(closed: String) async throws {
    let library = try TestLibrary(inboxInside: false), id = try await library.addDocument()
    let before = library.checksums(), entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    let document = try library.store.document(id)
    try await library.withoutAccess(to: closed == "library" ? "" : "../_Inbox") {
        await #expect(throws: FilingError.store(.accessLost)) { try await library.services().recovery.run() }
    }
    #expect(try library.store.plannedEntries() == [entry])
    #expect(try library.store.document(id) == document)
    #expect(try await library.services().recovery.run() == [.repeated(entry.id)])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Folders without access

/// The original was replaced by an atomic save, or is gone. With an unreadable folder nobody
/// can say which, but the entry must not block everything else.
@Test(arguments: [(false, false), (false, true), (true, false), (true, true)],
      [(JournalEntry.Kind.filing, JournalEntry.Trigger.user), (.filing, .automatic), (.correction, .user)])
func closesTheEntryIfAFolderCannotBeRead(
    isAt: (source: Bool, target: Bool), move: (kind: JournalEntry.Kind, trigger: JournalEntry.Trigger)
) async throws {
    let (isAtSource, isAtTarget) = isAt, (kind, trigger) = move
    let library = try TestLibrary(), inInbox = kind == .filing
    let source = inInbox ? Location.inbox(name: "Scan 1.pdf") : .folder(library.a.id, path: "x.pdf")
    let path = inInbox ? "_Inbox/Scan 1.pdf" : "A/x.pdf"
    let id = try await library.addDocument(at: source, content: "same", state: inInbox ? .pending : .filed)
    let other = try await library.addDocument(at: .inbox(name: "Scan 2.pdf"))
    let entry = try library.plan(id, to: .folder(library.b.id, path: "Name.pdf"), kind: kind, trigger: trigger)
    try library.addFolder("Old")
    if isAtSource {
        try Data("same".utf8).write(to: library.url.appending(path: path), options: .atomic)
    } else {
        try FileManager.default.removeItem(at: library.url.appending(path: path))
    }
    if isAtTarget { try library.addFile("B/Name.pdf", "same") }
    let before = library.checksums(), paths = library.paths(), document = try #require(try library.store.document(id))

    try await library.withoutAccess(to: "Old") {
        let outcome = try #require(try await library.services().recovery.run().first)
        let after = try #require(try library.store.document(id))
        switch (isAtSource, isAtTarget) {
        case (true, false):
            #expect(outcome == .leftInPlace(entry.id))
            if inInbox {
                #expect(after.state == .review && after.reasons.contains(.moveFailed))
            } else {
                #expect(after == document)
            }
        case (true, true):
            #expect(outcome == .bothFound(entry.id) && after.state == .review)
        default:
            guard case .neitherFound(entry.id, _, _) = outcome else { Issue.record("\(outcome)"); return }
            #expect(after.state == .missing)
        }
        #expect(try library.store.plannedEntries().isEmpty)
        #expect(library.paths() == paths)
        // It is still not clear whose file it is, but nothing else has to wait for that.
        if isAtSource { await #expect(throws: FilingError.store(.accessLost)) { try await file(id, in: library) } }
        try await file(other, in: library)
        _ = try await library.services().filer.renameFolder(library.a.id, to: "C")
    }
    if isAtSource {
        try await file(id, in: library)
        try library.expectConsistentIndex(library.store, [id, other])
    }
    #expect(library.checksums() == before)
}

/// Waiting for the download of one folder does not help if another one cannot be read.
@Test(arguments: ["A", "B"]) func doesNotWaitForADownloadInVain(closed: String) async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: "same")
    let entry = try library.plan(id, to: .library(path: "Name.pdf"))
    try library.edit("_Inbox/Scan 1.pdf", atomically: true)
    let before = library.checksums()
    try library.files.makePlaceholder(library.url.appending(path: closed == "A" ? "B" : "A"))
    try await library.withoutAccess(to: closed) {
        let outcomes = try await library.services().recovery.run()
        #expect(outcomes == [.leftInPlace(entry.id)])
    }
    #expect(try library.store.document(id)?.state == .review)
    #expect(try library.store.plannedEntries().isEmpty)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    #expect(library.checksums() == before)
}

/// The search is not needed as long as the file ID is right.
@Test func movesAndUndoesNextToAnUnreadableFolder() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(), before = library.checksums()
    try library.addFolder("Old")
    try library.addFolder("Old/Inactive")
    try library.store.save(folder("Old/Inactive", isActive: false))
    try await library.withoutAccess(to: "Old") {
        try await file(id, in: library)
        _ = try await library.services().filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
        // Back into a folder, and then into the inbox.
        try await undo(id, in: library)
        #expect(library.paths() == ["B/Name.pdf"])
        try await undo(id, in: library)
    }
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The file ID proves where the document is, even if its content cannot be read.
@Test(arguments: [false, true], [false, true])
func closesTheEntryOfAnUnreadableFile(hasMoved: Bool, isEdited: Bool) async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    let entry = try library.plan(id, to: .folder(library.b.id, path: "Name.pdf"))
    let path = hasMoved ? "B/Name.pdf" : "_Inbox/Scan 1.pdf"
    if hasMoved { try library.moveByHand("_Inbox/Scan 1.pdf", to: path) }
    if isEdited { try library.edit(path, atomically: false) }
    let before = library.checksums()
    try await library.withoutAccess(to: path) {
        let outcomes = try await library.services().recovery.run()
        #expect(outcomes == [hasMoved ? .completed(entry.id) : .leftInPlace(entry.id)])
    }
    let document = try #require(try library.store.document(id))
    #expect(document.state == (hasMoved ? .filed : .review))
    if hasMoved { #expect(document.sha256 == (isEdited ? nil : entry.sha256)) }
    #expect(try library.store.plannedEntries().isEmpty)
    #expect(library.paths() == [path])
    #expect(library.checksums() == before)
}

/// The source proves that nothing moved, so the target does not matter.
@Test func closesTheEntryIfTheTargetFolderCannotBeRead() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    let before = library.checksums(), entry = try library.plan(id, to: .folder(library.b.id, path: "Name.pdf"))
    try await library.withoutAccess(to: "B") {
        let outcomes = try await library.services().recovery.run()
        #expect(outcomes == [.leftInPlace(entry.id)])
        #expect(try library.store.document(id)?.state == .review)
        #expect(try library.store.plannedEntries().isEmpty)
    }
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Folders that are only in iCloud

@Test func asksForAFolderThatItHasToSearch() async throws {
    let (library, id) = try await libraryWithAStranger(movedTo: "B/kept.pdf")
    let before = library.checksums(), paths = library.paths(), cloud = library.url.appending(path: "B")
    try library.files.makePlaceholder(cloud)
    for attempt in [file, undo] {
        library.files.state.withLock { $0.downloads = [] }
        await #expect(throws: FilingError.store(.notLocal)) { try await attempt(id, library, nil) }
        #expect(library.files.state.withLock { Set($0.downloads.map(\.lastPathComponent)) } == ["B"])
    }
    #expect(library.paths() == paths)
    // Downloaded: now the retry knows better.
    library.files.state.withLock { $0.placeholders = [] }
    await #expect(throws: FilingError.sourceMissing) { try await file(id, in: library) }
    try await undo(id, in: library)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The folder of the document or of the target, or one around it.
@Test(arguments: ["A", "A/N", "B"]) func asksForAFolderOnTheWay(path: String) async throws {
    let library = try TestLibrary()
    try library.addFolder("A/N")
    let id = try await library.addDocument(at: .folder(library.a.id, path: "N/x.pdf"), state: .filed)
    let before = library.checksums()
    func move() async throws {
        _ = try await library.services().filer
            .move(id, to: library.b.id, subfolder: "2025", name: "x.pdf", kind: .correction, trigger: .user)
    }
    try library.files.makePlaceholder(library.url.appending(path: path))
    await #expect(throws: FilingError.store(.notLocal)) { try await move() }
    #expect(library.files.state.withLock { Set($0.downloads.map(\.lastPathComponent)) }.contains(URL(filePath: path).lastPathComponent))
    #expect(try library.store.plannedEntries().isEmpty)
    #expect(library.paths() == ["A/N/x.pdf"])
    library.files.state.withLock { $0.placeholders = [] }
    try await move()
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Like a document that has to be downloaded: recovery asks for the folder and waits, because
/// a folder that is not here yet says nothing about the document.
@Test(arguments: [false, true]) func recoveryWaitsForAFolder(isTarget: Bool) async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: "same")
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"), kind: isTarget ? .filing : .correction)
    if !isTarget { try library.moveByHand("_Inbox/Scan 1.pdf", to: "B/Kept.pdf") }
    if !isTarget { try library.addFile("_Inbox/Scan 1.pdf", "same") }
    let before = library.checksums(), document = try library.store.document(id), name = isTarget ? "A" : "B"
    try library.files.makePlaceholder(library.url.appending(path: name))
    #expect(try await library.services().recovery.run() == [])
    #expect(try library.store.plannedEntries() == [entry])
    #expect(try library.store.document(id) == document)
    #expect(library.files.state.withLock { Set($0.downloads.map(\.lastPathComponent)) } == [name])
    library.files.state.withLock { $0.placeholders = [] }
    let outcome = try #require(try await library.services().recovery.run().first)
    if isTarget {
        #expect(outcome == .repeated(entry.id))
        try library.expectConsistentIndex(library.store, [id])
    } else {
        guard case .neitherFound(entry.id, _, _) = outcome else { Issue.record("\(outcome)"); return }
    }
    #expect(library.checksums() == before)
}

// MARK: Changes during the search

/// The folder with the document gets another name just before it is read.
@Test(arguments: [false, true]) func searchesAgainIfAFolderDisappears(isRenamedEveryTime: Bool) async throws {
    let (library, id) = try await libraryWithAStranger(movedTo: "kept.pdf")
    try library.addFolder("X1")
    try library.moveByHand("kept.pdf", to: "X1/kept.pdf")
    let before = library.checksums(), renames = Mutex(0)
    let files = TestFiles(beforeList: { url in
        let name = url.lastPathComponent
        guard name.hasPrefix("X") else { return }
        renames.withLock {
            guard isRenamedEveryTime || $0 == 0 else { return }
            $0 += 1
            try? library.moveByHand(name, to: "X\($0 + 1)")
        }
    })
    let expected: (FilingError, FilingError) = isRenamedEveryTime
        ? (.store(.other(EAGAIN)), .store(.other(EAGAIN))) : (.sourceMissing, .sourceMissing)
    await #expect(throws: expected.0) { try await file(id, in: library, files: files) }
    if isRenamedEveryTime { await #expect(throws: expected.1) { try await undo(id, in: library, files: files) } }
    #expect(try library.files.entry(at: library.url.appending(path: "B/Name.pdf")) == nil)
    try await undo(id, in: library)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The document moves from a folder that was not read yet into one that was. No folder
/// disappears, so only a second look finds it.
@Test func looksTwiceBeforeItSaysNowhere() async throws {
    let (library, id) = try await libraryWithAStranger(movedTo: "kept.pdf")
    for name in ["X1", "X2"] { try library.addFolder(name) }
    try library.moveByHand("kept.pdf", to: "X1/kept.pdf")
    let before = library.checksums(), listed = Mutex<Set<String>>([])
    let files = TestFiles(beforeList: { url in
        let name = url.lastPathComponent
        guard name.hasPrefix("X"), listed.withLock({ $0.count }) < 2 else { return }
        listed.withLock { _ = $0.insert(name) }
        try? library.moveByHand("\(name)/kept.pdf", to: "\(name == "X1" ? "X2" : "X1")/kept.pdf")
    })
    await #expect(throws: FilingError.sourceMissing) { try await file(id, in: library, files: files) }
    #expect(listed.withLock { $0.count } == 2)
    try await undo(id, in: library)
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The first search is not complete, because a folder disappears. In the second one, the document
/// moves at the wrong moment. Only two complete searches prove that it is nowhere.
@Test func countsOnlyCompleteSearches() async throws {
    let (library, id) = try await libraryWithAStranger(movedTo: "kept.pdf")
    for name in ["X1", "X2", "Y1"] { try library.addFolder(name) }
    try library.moveByHand("kept.pdf", to: "X1/kept.pdf")
    let before = library.checksums(), search = Mutex(0), listed = Mutex<Set<String>>([])
    let files = TestFiles(beforeList: { url in
        let name = url.lastPathComponent
        if name == "library" { search.withLock { $0 += 1 } }
        // Library and inbox are not read by anything else here.
        switch search.withLock({ $0 }) {
        case 1 where name.hasPrefix("X") || name == "Y1":
            for (folder, other) in [("X1", "X3"), ("X2", "X4")] { try? library.moveByHand(folder, to: other) }
        case 2 where name.hasPrefix("X"):
            guard listed.withLock({ $0.count }) < 2 else { return }
            listed.withLock { _ = $0.insert(name) }
            try? library.moveByHand("\(name)/kept.pdf", to: "\(name == "X3" ? "X4" : "X3")/kept.pdf")
        default: break
        }
    })
    await #expect(throws: FilingError.sourceMissing) { try await file(id, in: library, files: files) }
    #expect(search.withLock { $0 } == 3 && listed.withLock { $0 } == ["X3", "X4"])
    #expect(try library.files.entry(at: library.url.appending(path: "B/Name.pdf")) == nil)
    try await undo(id, in: library)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The same for a folder of the list. The new one in its place must not become the known one.
@Test func countsOnlyCompleteSearchesForFolders() async throws {
    let library = try TestLibrary()
    var a = library.a
    a.fileID = try #require(try library.files.entry(at: library.url.appending(path: "A"))).fileID
    try library.store.save(a)
    for name in ["X1", "X2"] { try library.addFolder(name) }
    try library.moveByHand("A", to: "X1/C")
    try library.addFolder("A")
    let search = Mutex(0), listed = Mutex<Set<String>>([])
    let files = TestFiles(beforeList: { url in
        let name = url.lastPathComponent
        if name == "library" { search.withLock { $0 += 1 } }
        guard search.withLock({ $0 }) == 3 else {
            // After `checkRoots`, the first search.
            if search.withLock({ $0 }) == 2, name.hasPrefix("X") {
                for (folder, other) in [("X1", "X3"), ("X2", "X4")] { try? library.moveByHand(folder, to: other) }
            }
            return
        }
        guard name.hasPrefix("X"), listed.withLock({ $0.count }) < 2 else { return }
        listed.withLock { _ = $0.insert(name) }
        try? library.moveByHand("\(name)/C", to: "\(name == "X3" ? "X4" : "X3")/C")
    })
    let services = library.services(files: files)
    let service = FolderService(files: files, store: library.store, roots: library.roots, filer: services.filer)
    #expect(try await service.refresh().unchecked == [a.id])
    #expect(try library.store.folders().first == a)
}
