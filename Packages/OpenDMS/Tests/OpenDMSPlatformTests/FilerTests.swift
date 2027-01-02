import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// MARK: Locations

private func folder(_ path: String, isActive: Bool = true) -> Folder {
    Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: isActive)
}

@Test func translatesLocationsBothWays() {
    let roots = Roots(library: URL(filePath: "/L"), inbox: URL(filePath: "/L/_Inbox"))
    let a = folder("A"), nested = folder("A/N"), umlaut = folder("Beh\u{F6}rden"), folders = [a, nested, umlaut]
    let pairs: [(String, Location)] = [
        ("/L/_Inbox/x.pdf", .inbox(name: "x.pdf")), ("/L/A/x.pdf", .folder(a.id, path: "x.pdf")),
        ("/L/A/2025/x.pdf", .folder(a.id, path: "2025/x.pdf")), ("/L/A/N/x.pdf", .folder(nested.id, path: "x.pdf")),
        ("/L/AN/x.pdf", .library(path: "AN/x.pdf")), ("/L/x.pdf", .library(path: "x.pdf")),
        ("/L/A/N", .library(path: "A/N")),
        ("/L/Beho\u{308}rden/Gebu\u{308}hr #1%20?.pdf", .folder(umlaut.id, path: "Geb\u{FC}hr #1%20?.pdf")),
    ]
    for (path, location) in pairs {
        #expect(roots.location(of: URL(filePath: path), folders: folders) == location)
        #expect(roots.url(for: location, folders: folders)?.path(percentEncoded: false) == path)
    }
    // Nobody files a document there, and the inbox is without its subfolders.
    for path in ["/L/_Inbox", "/L/_Inbox/deeper/x.pdf"] { #expect(roots.location(of: URL(filePath: path), folders: folders) == nil) }
    guard case .folder(_, let path) = roots.location(of: URL(filePath: pairs.last!.0), folders: folders) else { Issue.record(); return }
    #expect(path.unicodeScalars.contains("\u{FC}"))
}

@Test func resolvesNothingOutsideTheRoots() {
    let roots = Roots(library: URL(filePath: "/L"), inbox: URL(filePath: "/I"))
    let a = folder("A"), escaping = folder("../X"), whole = folder("")
    let folders = [a, escaping, whole]
    for path in ["../x", "a/../../x", "..", ".", "", "/x", "a//x", "a/", "a/./x", "a\0b", "../\u{301}x"] {
        #expect(roots.url(for: .library(path: path), folders: folders) == nil)
        #expect(roots.url(for: .folder(a.id, path: path), folders: folders) == nil)
        #expect(roots.url(for: .inbox(name: path), folders: folders) == nil)
    }
    #expect(roots.url(for: .inbox(name: "a/x"), folders: folders) == nil)
    for id in [escaping.id, whole.id, FolderID()] { #expect(roots.url(for: .folder(id, path: "x"), folders: folders) == nil) }
    for path in ["/x", "/L", "/L/", "/I", "/LX/x", "/L/../x", "/L/A/../../x", "/I/deeper/x"] {
        #expect(roots.location(of: URL(filePath: path), folders: folders) == nil)
    }
    #expect(roots.location(of: URL(string: "https://example.com/L/x")!, folders: folders) == nil)
}

@Test func prefersTheActiveOfTwoEqualFolders() {
    let roots = Roots(library: URL(filePath: "/L"), inbox: URL(filePath: "/I"))
    let old = folder("A", isActive: false), new = folder("A")
    for folders in [[old, new], [new, old]] {
        #expect(roots.location(of: URL(filePath: "/L/A/x"), folders: folders) == .folder(new.id, path: "x"))
    }
}

// MARK: Moving

@Test func filesADocument() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    let original = try #require(try library.store.document(id)), before = library.checksums()
    let states = Mutex<[JournalEntry.State?]>([])
    let filer = library.services(fault: { _ in
        states.withLock { $0.append(try? library.store.journal(for: id).first?.state) }
    }).filer

    let filed = try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)

    #expect(states.withLock { $0 } == [.planned, .planned, .planned])
    #expect(filed.state == .filed && filed.location == .folder(library.a.id, path: "Name.pdf"))
    #expect(filed.reasons.isEmpty && filed.folderID == library.a.id && filed.filedAt != nil)
    #expect(try library.store.document(id) == filed)
    let entry = try #require(try library.store.journal(for: id).first)
    #expect(entry.state == .done && entry.kind == .filing && entry.trigger == .user && entry.finishedAt != nil)
    #expect(entry.source == .inbox(name: "Scan 1.pdf") && entry.target == filed.location)
    #expect(entry.fileID == original.fileID && entry.size == original.size && entry.sha256 == original.sha256)
    #expect(library.paths() == ["A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func triesTheNextNameAndNotesItFirst() async throws {
    let library = try TestLibrary()
    try library.addFile("A/Name.pdf")
    try library.addFile("A/Name (2).pdf")
    let id = try await library.addDocument(), before = library.checksums()
    let targets = Mutex<[Location?]>([])
    let files = TestFiles(beforeMove: { _, _ in
        targets.withLock { $0.append(try? library.store.plannedEntries().first?.target) }
    })
    let filed = try await library.services(files: files).filer
        .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    let names = ["Name.pdf", "Name (2).pdf", "Name (3).pdf"].map { Location.folder(library.a.id, path: $0) }
    #expect(targets.withLock { $0 } == names)
    #expect(filed.location == names[2])
    #expect(try library.store.journal(for: id).map(\.target) == [names[2]])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func createsAMissingSubfolder() async throws {
    let library = try TestLibrary()
    let ids = [
        try await library.addDocument(state: .pending), try await library.addDocument(at: .inbox(name: "Scan 2.pdf"), state: .pending),
    ]
    let before = library.checksums(), filer = library.services().filer
    for id in ids {
        _ = try await filer.move(id, to: library.a.id, subfolder: "2025", name: "Name.pdf", kind: .filing, trigger: .automatic)
    }
    #expect(library.paths() == ["A/2025/Name.pdf", "A/2025/Name (2).pdf"])
    try library.expectConsistentIndex(library.store, ids)
    #expect(library.checksums() == before)
}

@Test func storesComposedNames() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let filed = try await library.services().filer
        .move(id, to: library.a.id, subfolder: "Jahrgu\u{308}nge", name: "Beho\u{308}rde.pdf", kind: .filing, trigger: .user)
    guard case .folder(_, let path) = filed.location else { Issue.record(); return }
    #expect(path.unicodeScalars.elementsEqual("Jahrg\u{FC}nge/Beh\u{F6}rde.pdf".unicodeScalars))
    #expect(library.checksums() == before)
}

/// Nothing is written before these checks, so nothing has to be cleaned up.
private func expectRefusal(
    _ expected: FilingError, _ library: TestLibrary, _ id: DocumentID, files: (any FileStore)? = nil,
    folder: FolderID? = nil, subfolder: String? = nil, name: String = "Name.pdf", kind: JournalEntry.Kind = .filing,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let before = library.checksums(), paths = library.paths(), document = try library.store.document(id)
    await #expect(throws: expected, sourceLocation: sourceLocation) {
        try await library.services(files: files).filer
            .move(id, to: folder ?? library.a.id, subfolder: subfolder, name: name, kind: kind, trigger: .user)
    }
    #expect(library.paths() == paths, sourceLocation: sourceLocation)
    #expect(try library.store.document(id) == document, sourceLocation: sourceLocation)
    #expect(try library.store.journal(for: id).isEmpty, sourceLocation: sourceLocation)
    #expect(library.checksums() == before, sourceLocation: sourceLocation)
}

@Test func refusesAChangedFile() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    try Data("changed".utf8).write(to: library.inbox.appending(path: "Scan 1.pdf"))
    try await expectRefusal(.contentChanged, library, id)
}

@Test func refusesAMissingFile() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    try await expectRefusal(.sourceMissing, library, DocumentID())
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "elsewhere.pdf")
    try await expectRefusal(.sourceMissing, library, id)
}

@Test func refusesAMissingOrRemovedFolder() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    let unknown = FolderID()
    try await expectRefusal(.folderMissing(unknown), library, id, folder: unknown)
    try library.moveByHand("A", to: "Elsewhere")
    try await expectRefusal(.folderMissing(library.a.id), library, id, subfolder: "2025")
    // A link could lead out of the library.
    try FileManager.default.createSymbolicLink(at: library.url.appending(path: "A"), withDestinationURL: library.root)
    try await expectRefusal(.folderMissing(library.a.id), library, id)
    var removed = library.b
    removed.isActive = false
    try library.store.save(removed)
    try await expectRefusal(.folderMissing(removed.id), library, id, folder: removed.id)
}

@Test func refusesWhatIsNotOneName() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    for name in ["", ".", "..", "../x.pdf", "a/b.pdf", "/x.pdf", "a\0.pdf"] {
        try await expectRefusal(.store(.other(EINVAL)), library, id, name: name)
        try await expectRefusal(.store(.other(EINVAL)), library, id, subfolder: name)
    }
    for kind in [JournalEntry.Kind.undo, .folderRename] {
        try await expectRefusal(.store(.other(EINVAL)), library, id, kind: kind)
    }
}

@Test func asksForTheDownloadOfAPlaceholder() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), scan = library.inbox.appending(path: "Scan 1.pdf")
    try library.files.makePlaceholder(scan)
    try await expectRefusal(.store(.notLocal), library, id)
    #expect(library.files.state.withLock { $0.downloads } == [scan])
}

@Test func refusesEverythingWithoutTheLibrary() async throws {
    let library = try TestLibrary(inboxInside: false)
    let id = try await library.addDocument(), before = library.checksums()
    try FileManager.default.moveItem(at: library.url, to: library.root.appending(path: "away"))
    await #expect(throws: FilingError.store(.notFound)) {
        try await library.services().filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    #expect(try library.store.journal(for: id).isEmpty)
    #expect(library.checksums() == before)
}

// MARK: Failed moves

@Test(arguments: [
    (FileStoreError.exclusiveRenameUnsupported, ReviewReason.exclusiveMoveUnsupported),
    (.noSpace, .moveFailed), (.accessLost, .moveFailed), (.other(EIO), .moveFailed),
])
func leavesTheFileAfterAFailedMove(error: FileStoreError, reason: ReviewReason) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(state: .pending), before = library.checksums()
    library.files.failNextMoves(error)
    let filer = library.services().filer
    await #expect(throws: FilingError.store(error)) {
        try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .automatic)
    }
    let document = try #require(try library.store.document(id))
    #expect(document.state == .review && document.reasons == [reason] && document.location == .inbox(name: "Scan 1.pdf"))
    #expect(try library.store.journal(for: id).map(\.state) == [.failed])
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    // The next attempt is not held up by the failed one.
    _ = try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    #expect(library.checksums() == before)
}

@Test func endsTheEntryIfAFileHasTheNameOfTheSubfolder() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    try library.addFile("A/2025")
    let before = library.checksums()
    await #expect(throws: FilingError.nameTaken) {
        try await library.services().filer
            .move(id, to: library.a.id, subfolder: "2025", name: "Name.pdf", kind: .filing, trigger: .user)
    }
    #expect(try library.store.document(id)?.reasons.contains(.moveFailed) == true)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The file or the folder disappears between the entry and the move.
@Test func explainsWhatWasNotFound() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let folderGoes = TestFiles(beforeMove: { _, _ in try? library.moveByHand("A", to: "Away") })
    await #expect(throws: FilingError.folderMissing(library.a.id)) {
        try await library.services(files: folderGoes).filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    #expect(try library.store.document(id)?.state == .review && library.store.plannedEntries().isEmpty)
    let fileGoes = TestFiles(beforeMove: { _, _ in try? library.moveByHand("_Inbox/Scan 1.pdf", to: "Away/x.pdf") })
    await #expect(throws: FilingError.sourceMissing) {
        try await library.services(files: fileGoes).filer
            .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    #expect(try library.store.journal(for: id).map(\.state) == [.failed, .failed])
    #expect(library.checksums() == before)
}

@Test func waitsIfTheFileWasEvictedMeanwhile() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums(), document = try library.store.document(id)
    library.files.failNextMoves(.notLocal)
    await #expect(throws: FilingError.store(.notLocal)) {
        try await library.services().filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    #expect(try library.store.document(id) == document)
    #expect(try library.store.journal(for: id).map(\.state) == [.notMoved])
    #expect(library.files.state.withLock { $0.downloads.count } == 1)
    #expect(library.checksums() == before)
}

enum SaveTime: CaseIterable, Sendable { case beforeTheJournal, beforeTheMove, afterTheMove }

/// An app saves into the same file with the same size, after the app has read it. Only the date shows it, and
/// only other content matters.
@Test(arguments: SaveTime.allCases, [true, false])
func neverFilesContentThatNobodyHasRead(time: SaveTime, isNew: Bool) async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: "12345")
    try library.store.saveText([PageText(page: 1, text: "12345", source: .ocr)], for: id)
    @Sendable func save(_ file: URL) throws { try Data((isNew ? "54321" : "12345").utf8).write(to: file) }
    let files = TestFiles(
        beforeMove: { source, _ in if time == .beforeTheMove { try save(source) } },
        afterMove: { _, target in if time == .afterTheMove { try save(target) } })
    let services = library.services(files: files), scan = library.inbox.appending(path: "Scan 1.pdf")
    func file() async throws -> Document {
        try await services.filer.exclusively {
            try await services.filer.perform(
                id, to: .folder(library.a.id, path: "x.pdf"), kind: .filing, trigger: .user, undoes: nil
            ) { if time == .beforeTheJournal { try save(scan) } }
        }
    }
    if time == .beforeTheJournal {
        await #expect(throws: FilingError.contentChanged) { try await file() }
        #expect(try library.paths() == ["_Inbox/Scan 1.pdf"] && library.store.journal(for: id).isEmpty)
        return
    }
    if isNew {
        // As for another size.
        await #expect(throws: FilingError.fileNotFound) { try await file() }
        let planned = try #require(try library.store.plannedEntries().first)
        #expect(try await services.recovery.run() == [.completed(planned.id)])
    } else {
        #expect(try await file().state == .filed)
    }
    try library.expectConsistentIndex(library.store, [id])
    let url = library.url.appending(path: "A/x.pdf")
    #expect(try library.store.document(id)?.modified == files.entry(at: url)?.modified)
    #expect(try library.store.text(of: id).map(\.text) == (isNew ? [] : ["12345"]))
}

/// The app that saves it keeps the file. Nobody knows the content then, so the entry waits.
@Test func waitsIfAFileSavedDuringTheMoveCannotBeRead() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: "12345"), held = Mutex<TestFiles?>(nil)
    let files = TestFiles(afterMove: { _, target in
        try Data("54321".utf8).write(to: target)
        held.withLock { $0 }?.state.withLock { _ = $0.held.insert("x.pdf") }
    })
    held.withLock { $0 = files }
    let services = library.services(files: files)
    await #expect(throws: FilingError.store(.notLocal)) {
        try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    }
    #expect(try await services.recovery.run().isEmpty)
    let planned = try #require(try library.store.plannedEntries().first)
    files.state.withLock { $0.held = [] }
    #expect(try await services.recovery.run() == [.completed(planned.id)])
    try library.expectConsistentIndex(library.store, [id])
}

/// The entry stays planned and blocks this document until `Recovery` has looked at it.
@Test(arguments: [false, true]) func neverReportsAnUnprovenSuccess(anotherFileIsThere: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument()
    if anotherFileIsThere { try library.addFile("B/another.pdf") }
    let before = library.checksums()
    let files = TestFiles(afterMove: { _, _ in
        try library.moveByHand("A/Name.pdf", to: "B/elsewhere.pdf")
        if anotherFileIsThere { try library.moveByHand("B/another.pdf", to: "A/Name.pdf") }
    })
    let filer = library.services(files: files).filer
    await #expect(throws: FilingError.fileNotFound) {
        try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    let planned = try #require(try library.store.plannedEntries().first)
    #expect(try library.store.document(id)?.state == .review)
    await #expect(throws: FilingError.unfinished(planned.id)) {
        try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    await #expect(throws: FilingError.unfinished(planned.id)) { try await filer.renameFolder(library.a.id, to: "C") }
    #expect(library.checksums() == before)
}

@Test func leavesTheEntryPlannedIfDoneCannotBeWritten() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let store = PoweredStore(base: library.store, power: Power(), refusedState: .done)
    await #expect(throws: Power.Cut.self) {
        try await library.services(store: store).filer
            .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    let planned = try #require(try library.store.plannedEntries().first)
    #expect(try await library.services().recovery.run() == [.completed(planned.id)])
    #expect(library.paths() == ["A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// Some network volumes report an error for a rename that did happen.
@Test func believesTheFileSystemRatherThanTheError() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let files = TestFiles(afterMove: { _, _ in throw FileStoreError.other(EIO) })
    let filed = try await library.services(files: files).filer
        .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    #expect(filed.state == .filed)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func keepsTheFilingDateInACorrection() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums(), filer = library.services().filer
    let filed = try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    let corrected = try await filer.move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
    #expect(corrected.filedAt == filed.filedAt && corrected.folderID == library.b.id)
    // Its own name is not taken, and changing only the case works.
    for name in ["Name.pdf", "NAME.pdf"] {
        let same = try await filer.move(id, to: library.b.id, subfolder: nil, name: name, kind: .correction, trigger: .user)
        #expect(same.location == .folder(library.b.id, path: name))
        #expect(library.paths() == ["B/\(name)"])
    }
    #expect(library.checksums() == before)
}

/// Outside the inbox, files belong to the user, who may edit them.
@Test(arguments: [false, true]) func correctsAnEditedDocument(atomically: Bool) async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), filer = library.services().filer
    let filed = try await filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try library.edit("A/Name.pdf", atomically: atomically)
    let before = library.checksums()
    let corrected = try await filer.move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
    #expect(corrected.sha256 != filed.sha256 && corrected.size != filed.size)
    let entry = try #require(try library.store.journal(for: id).first)
    #expect(entry.sha256 == corrected.sha256 && entry.size == corrected.size && entry.fileID == corrected.fileID)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The file at the indexed place is not always the document's own.
@Test func neverMovesTheFileOfAnotherDocument() async throws {
    let library = try TestLibrary()
    for location in [Location.inbox(name: "x.pdf"), .folder(library.a.id, path: "x.pdf")] {
        let first = try await library.addDocument(at: location, content: "same")
        let file = try #require(library.roots.url(for: location, folders: [library.a]))
        try FileManager.default.removeItem(at: file)
        let second = try await library.addDocument(at: location, content: "same")
        try await expectRefusal(.sourceMissing, library, first, folder: library.b.id)
        let before = library.checksums()
        _ = try await library.services().filer
            .move(second, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
        try library.expectConsistentIndex(library.store, [second])
        #expect(library.checksums() == before)
    }
}

/// The user moved the document and put another file at its place, which is in no index entry.
@Test(arguments: [false, true]) func neverMovesAStranger(isInInbox: Bool) async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(content: "same")
    if !isInInbox {
        _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    }
    let place = isInInbox ? "_Inbox/Scan 1.pdf" : "A/Name.pdf"
    try library.moveByHand(place, to: "A/kept.pdf")
    let stranger = try library.addFile(place, isInInbox ? "same" : "other"), strangerID = try library.files.entry(at: stranger)?.fileID
    let before = library.checksums(), paths = library.paths(), document = try library.store.document(id)
    let entries = try library.store.journal(for: id)
    await #expect(throws: FilingError.sourceMissing) {
        try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
    }
    #expect(library.paths() == paths)
    #expect(try library.store.document(id) == document)
    #expect(try library.store.journal(for: id) == entries)
    if let entry = try services.undo.undoableEntry(for: id) {
        #expect(try await services.undo.undo(entry.id).fileID == document?.fileID)
        #expect(library.paths() == ["_Inbox/Scan 1.pdf", place])
        try library.expectConsistentIndex(library.store, [id])
    }
    #expect(try library.files.entry(at: stranger)?.fileID == strangerID)
    #expect(library.checksums() == before)
}

/// The document could be in the folder that cannot be read, so nobody knows whose file it is.
@Test func movesNothingIfItCannotLookEverywhere() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument()
    _ = try await services.filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    for name in ["Closed", ".closed"] { try library.addFolder(name) }
    try library.moveByHand("A/Name.pdf", to: "Closed/Name.pdf")
    try library.addFile("A/Name.pdf")
    let before = library.checksums(), paths = library.paths(), entry = try #require(try services.undo.undoableEntry(for: id))
    library.files.state.withLock { $0.unreadable = ["Closed"] }
    await #expect(throws: FilingError.store(.accessLost)) { try await services.undo.undo(entry.id) }
    await #expect(throws: FilingError.store(.accessLost)) {
        try await services.filer
            .move(id, to: library.b.id, subfolder: nil, name: "Name.pdf", kind: .correction, trigger: .user)
    }
    #expect(library.paths() == paths)
    // Hidden folders without access are normal, for example the trash of a disk.
    library.files.state.withLock { $0.unreadable = [".closed"] }
    #expect(try await services.undo.undo(entry.id).location == .inbox(name: "Scan 1.pdf"))
    #expect(library.paths() == ["_Inbox/Scan 1.pdf", "A/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// A name in the inbox is used again and again, so it proves nothing.
@Test func needsTheFileIDInTheInboxWithoutAChecksum() async throws {
    let library = try TestLibrary(), scan = library.inbox.appending(path: "Scan 1.pdf")
    let id = try await library.addDocument()
    var document = try #require(try library.store.document(id))
    document.sha256 = nil
    try library.store.save(document)
    let original = try Data(contentsOf: scan)
    try FileManager.default.removeItem(at: scan)
    try library.addFile("_Inbox/Scan 1.pdf")
    try await expectRefusal(.contentChanged, library, id)

    let other = try await library.addDocument(at: .inbox(name: "Scan 2.pdf"), content: String(decoding: original, as: UTF8.self))
    var second = try #require(try library.store.document(other))
    second.sha256 = nil
    try library.store.save(second)
    let before = library.checksums()
    _ = try await library.services().filer
        .move(other, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    try library.expectConsistentIndex(library.store, [other])
    #expect(library.checksums() == before)
}

// MARK: Folders

@Test func renamesAFolderAndKeepsItsDocuments() async throws {
    let library = try TestLibrary()
    try library.addFolder("A/N")
    let nested = folder("A/N")
    try library.store.save(nested)
    let ids = [
        try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed),
        try await library.addDocument(at: .folder(nested.id, path: "y.pdf"), state: .filed),
        try await library.addDocument(at: .folder(library.b.id, path: "z.pdf"), state: .filed),
    ]
    let before = library.checksums()
    let renamed = try await library.services().filer.renameFolder(library.a.id, to: "Beho\u{308}rden")
    #expect(renamed.path.unicodeScalars.elementsEqual("Beh\u{F6}rden".unicodeScalars) && renamed.fileID != nil)
    #expect(library.paths() == ["Behörden/x.pdf", "Behörden/N/y.pdf", "B/z.pdf"])
    #expect(try library.store.folders().map(\.path) == ["Behörden", "B", "Behörden/N"])
    let entry = try #require(try library.store.journal(before: nil, limit: 9).first)
    #expect(entry.kind == .folderRename && entry.state == .done && entry.folderID == library.a.id && entry.sha256 == nil)
    #expect(entry.source == .library(path: "A") && entry.target == .library(path: "Behörden"))
    _ = try await library.services().filer.renameFolder(nested.id, to: "M")
    #expect(try library.store.folders().last?.path == "Behörden/M")
    try library.expectConsistentIndex(library.store, ids)
    #expect(library.checksums() == before)
}

@Test func changesOnlyTheCaseOfAFolder() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let before = library.checksums()
    #expect(try await library.services().filer.renameFolder(library.a.id, to: "a").path == "a")
    #expect(library.paths() == ["a/x.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

@Test func refusesATakenFolderName() async throws {
    let library = try TestLibrary()
    try library.addFile("C")
    var gone = folder("Gone", isActive: false)
    gone.details = "taken out of the list, and not on the disk"
    try library.store.save(gone)
    let before = library.checksums(), filer = library.services().filer
    for name in ["B", "b", "C", "gone", "_Inbox"] {
        await #expect(throws: FilingError.nameTaken) { try await filer.renameFolder(library.a.id, to: name) }
    }
    #expect(try library.store.folders().map(\.path) == ["A", "B", "Gone"])
    #expect(try library.store.plannedEntries().isEmpty)
    // The same name again is no move.
    let entries = try library.store.journal(before: nil, limit: 99).count
    #expect(try await filer.renameFolder(library.a.id, to: "A").path == "A")
    #expect(try library.store.journal(before: nil, limit: 99).count == entries)
    #expect(library.checksums() == before)
}

@Test func refusesUnsafeFolderNamesAndTheInbox() async throws {
    let library = try TestLibrary()
    let inbox = folder("_inbox")
    try library.store.save(inbox)
    let before = library.checksums(), filer = library.services().filer
    for name in ["", ".", "..", "a/b", "a:b", ".hidden", "a\nb", "a\0b", " a", "\u{202E}a"] {
        await #expect(throws: FilingError.store(.other(EINVAL))) { try await filer.renameFolder(library.a.id, to: name) }
    }
    await #expect(throws: FilingError.store(.other(EINVAL))) { try await filer.renameFolder(inbox.id, to: "C") }
    let around = TestLibraryWithDeepInbox(library)
    try around.prepare()
    await #expect(throws: FilingError.store(.other(EINVAL))) { try await around.filer.renameFolder(library.a.id, to: "C") }
    let unknown = FolderID()
    await #expect(throws: FilingError.folderMissing(unknown)) { try await filer.renameFolder(unknown, to: "C") }
    try library.moveByHand("B", to: "Elsewhere")
    await #expect(throws: FilingError.folderMissing(library.b.id)) { try await filer.renameFolder(library.b.id, to: "C") }
    #expect(try library.store.journal(before: nil, limit: 9).isEmpty)
    #expect(library.checksums() == before)
}

/// The inbox inside a configured folder: renaming that one would lose the inbox.
private struct TestLibraryWithDeepInbox {
    let library: TestLibrary
    let roots: Roots
    init(_ library: TestLibrary) {
        self.library = library
        roots = Roots(library: library.url, inbox: library.url.appending(path: "A/In"))
    }
    func prepare() throws { try library.addFolder("A/In") }
    var filer: Filer { Filer(files: library.files, store: library.store, roots: roots, clock: { Date() }) }
}

// MARK: One after the other

/// Without a queue, the actor would start the next operation while a move waits.
@Test func neverInterleavesOperations() async throws {
    let library = try TestLibrary()
    var ids: [DocumentID] = []
    for number in 1...8 { ids.append(try await library.addDocument(at: .inbox(name: "Scan \(number).pdf"))) }
    let before = library.checksums()
    let running = Mutex((now: 0, most: 0, total: 0))
    let files = TestFiles(
        beforeMove: { _, _ in
            running.withLock { $0.now += 1; $0.most = max($0.most, $0.now); $0.total += 1 }
            try await Task.sleep(for: .milliseconds(5))
        },
        afterMove: { _, _ in running.withLock { $0.now -= 1 } })
    let services = library.services(files: files)
    await withTaskGroup(of: Void.self) { group in
        for id in ids {
            group.addTask {
                _ = try? await services.filer
                    .move(id, to: library.a.id, subfolder: "2025", name: "\(id.rawValue).pdf", kind: .filing, trigger: .user)
                if let entry = try? services.undo.undoableEntry(for: id) { _ = try? await services.undo.undo(entry.id) }
                _ = try? await services.recovery.run()
            }
        }
        for name in ["C", "D", "E"] { group.addTask { _ = try? await services.filer.renameFolder(library.a.id, to: name) } }
    }
    let result = running.withLock { $0 }
    #expect(result.most == 1 && result.total == 19)
    let states = try library.store.journal(before: nil, limit: 99).map(\.state)
    #expect(states.count == 19 && states.allSatisfy { $0 == .done })
    try library.expectConsistentIndex(library.store, ids)
    #expect(library.checksums() == before)
}

/// The rename has to wait, otherwise the running move would lose its target folder.
@Test(.timeLimit(.minutes(1))) func aFolderRenameWaitsForTheRunningMove() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(), before = library.checksums()
    let (started, start) = AsyncStream.makeStream(of: Void.self)
    let isRenamed = Mutex(false)
    let files = TestFiles(beforeMove: { source, _ in
        guard source.lastPathComponent == "Scan 1.pdf" else { return }
        start.finish()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!isRenamed.withLock { $0 })
    })
    let filer = library.services(files: files).filer
    async let filed = filer.move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    for await _ in started {}
    _ = try await filer.renameFolder(library.a.id, to: "C")
    isRenamed.withLock { $0 = true }
    #expect(try await filed.location == .folder(library.a.id, path: "Name.pdf"))
    #expect(library.paths() == ["C/Name.pdf"])
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

// MARK: Putting a move on the disk

/// Otherwise a power failure could leave an entry that says `done` for a move that is lost.
@Test func flushesEveryMoveBeforeItIsDone() async throws {
    let library = try TestLibrary(), power = Power()
    let id = try await library.addDocument(), before = library.checksums()
    let services = library.services(
        files: PoweredFiles(base: library.files, power: power), store: PoweredStore(base: library.store, power: power))
    _ = try await services.filer
        .move(id, to: library.a.id, subfolder: "2025", name: "Name.pdf", kind: .filing, trigger: .user)
    _ = try await services.filer.renameFolder(library.a.id, to: "C")
    let rename = try #require(try library.store.journal(before: nil, limit: 1).first)
    _ = try await services.undo.undo(try #require(try services.undo.undoableEntry(for: id)).id)
    _ = try await services.undo.undoFolderRename(rename.id)

    let steps = ["moveExclusively(from:to:)", "flush(_:)", "finish done"]
    #expect(power.calls.filter(steps.contains) == Array(repeating: steps, count: 4).flatMap { $0 })
    let folder = library.url, inbox = library.inbox
    let expected = [
        // The subfolder is new, and so could be every folder above it.
        [folder.appending(path: "A/2025/Name.pdf"), inbox, folder, folder.appending(path: "A"), folder.appending(path: "A/2025")],
        [folder.appending(path: "C"), folder, folder],
        [inbox.appending(path: "Scan 1.pdf"), folder.appending(path: "C/2025"), inbox],
        [folder.appending(path: "A"), folder, folder],
    ]
    let flushes = library.files.state.withLock { $0.flushes }
    #expect(flushes.map { $0.map(RelativePath.init(absolute:)) } == expected.map { $0.map(RelativePath.init(absolute:)) })
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The folder from which the document came has no place anymore. Its new one is put on the disk.
@Test func flushesTheTargetWithoutAPlaceForTheSource() async throws {
    let library = try TestLibrary()
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let entry = try library.plan(id, to: .folder(library.b.id, path: "x.pdf"), kind: .correction)
    try library.moveByHand("A/x.pdf", to: "B/x.pdf")
    var lost = library.a
    lost.path = ""
    lost.isActive = false
    try library.store.save(lost)
    #expect(try await library.services().recovery.run() == [.completed(entry.id)])
    let flushed = library.files.state.withLock { $0.flushes }.flatMap { $0 }.map(RelativePath.init(absolute:))
    #expect(flushed == ["B/x.pdf", "", "B"].map { RelativePath(absolute: library.url.appending(path: $0)) })
}

/// The file has moved. Reporting a failure would be wrong.
@Test func finishesAMoveThatCannotBeFlushed() async throws {
    let library = try TestLibrary(), services = library.services()
    let id = try await library.addDocument(), before = library.checksums()
    library.files.state.withLock { $0.flushError = .other(ENOTSUP) }
    let filed = try await services.filer
        .move(id, to: library.a.id, subfolder: nil, name: "Name.pdf", kind: .filing, trigger: .user)
    #expect(filed.state == .filed && filed.reasons.isEmpty)
    #expect(try await services.filer.renameFolder(library.a.id, to: "C").path == "C")
    #expect(try library.store.journal(before: nil, limit: 9).map(\.state) == [.done, .done])
    #expect(library.files.state.withLock { $0.flushes.count } == 2)
    try library.expectConsistentIndex(library.store, [id])
    #expect(library.checksums() == before)
}

/// The same content in another file can be another scan. Only the user may file that.
@Test func filesAloneOnlyTheFileThatWasRead() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(content: "the same", state: .pending)
    let file = library.inbox.appending(path: "Scan 1.pdf"), filer = library.services().filer
    try Data("the same".utf8).write(to: file, options: .atomic)
    let before = library.checksums()
    await #expect(throws: FilingError.contentChanged) {
        try await filer.move(id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .automatic)
    }
    #expect(try library.store.journal(for: id).isEmpty)
    _ = try await filer.move(id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .user)
    #expect(library.checksums() == before)
    try library.expectConsistentIndex(library.store, [id])
}
