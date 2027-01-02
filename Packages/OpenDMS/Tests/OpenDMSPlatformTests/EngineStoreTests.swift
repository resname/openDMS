import Foundation
import GRDB
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

// What the engine keeps in the store, so that it survives the end of the app.

@Test func countsAttemptsUntilTheWorkIsDone() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(state: .pending)
    #expect(try library.store.attempts(for: id) == 0)
    #expect(try library.store.countAttempt(for: id) == 1 && library.store.attempts(for: id) == 1)
    #expect(try library.reopenedStore().countAttempt(for: id) == 2)
    try library.store.setAttempts(1, for: id)
    #expect(try library.store.countAttempt(for: id) == 2)

    var document = try #require(try library.store.document(id))
    try library.store.save(document)
    #expect(try library.store.countAttempt(for: id) == 3)
    document.state = .review
    try library.store.save(document)
    #expect(try library.store.countAttempt(for: id) == 1)
}

@Test func countsHowOftenAFileWasOpened() throws {
    let library = try TestLibrary(), store = library.store, url = try library.addFile("_Inbox/a.pdf", "1")
    let file = try #require(try library.files.entry(at: url))
    #expect(try store.openings(of: file) == 0 && store.countOpening(of: file) == 1)
    #expect(try library.reopenedStore().countOpening(of: file) == 2 && store.openings(of: file) == 2)
    let other = try #require(try library.files.entry(at: try library.addFile("_Inbox/b.pdf", "1")))
    #expect(try store.openings(of: other) == 0)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 5)], ofItemAtPath: url.path(percentEncoded: false))
    let edited = try #require(try library.files.entry(at: url))
    #expect(try store.openings(of: edited) == 0 && store.countOpening(of: edited) == 1)
    try store.forgetOpenings(of: edited)
    #expect(try store.openings(of: edited) == 0)
}

/// Also if the document leaves `pending` through the journal.
@Test func forgetsAttemptsWhenADocumentIsFiled() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(state: .pending)
    for _ in 1...2 { _ = try library.store.countAttempt(for: id) }
    _ = try await library.services().filer.move(
        id, to: library.a.id, subfolder: nil, name: "a.pdf", kind: .filing, trigger: .automatic)
    #expect(try library.store.countAttempt(for: id) == 1)
}

@Test func remembersMovesThatTheUserHasToHearAbout() async throws {
    let library = try TestLibrary(), store = library.store, id = try await library.addDocument()
    let first = try library.plan(id, to: .folder(library.a.id, path: "a.pdf"))
    let second = try library.plan(id, to: .folder(library.a.id, path: "b.pdf"))
    try store.noteMoves([first.id, second.id])
    try store.noteMoves([first.id])
    #expect(try library.reopenedStore().notedMoves() == [second, first])
    try store.finish(first.id, state: .notMoved, document: nil, folder: nil)
    #expect(try store.notedMoves().map(\.state) == [.planned, .notMoved])
    try store.forgetMoves([second.id, second.id, JournalID()])
    #expect(try store.notedMoves().map(\.id) == [first.id])
}

@Test func remembersHowLongFilesWait() throws {
    let library = try TestLibrary()
    let files = [
        WaitingFile(name: "B.pdf", fileID: .max, cause: .iCloud, since: Date(timeIntervalSinceReferenceDate: 5)),
        WaitingFile(name: "a.pdf", fileID: 1, cause: .otherApp, since: Date(timeIntervalSinceReferenceDate: 7)),
    ]
    try library.store.save(files)
    #expect(try library.reopenedStore().waitingFiles() == files)
    try library.store.save(Array(files.suffix(1)))
    #expect(try library.store.waitingFiles() == [files[1]])
}

// MARK: Errors

/// Damages the pages, like a bad disk or iCloud.
@Test func tellsADamagedDatabase() throws {
    let folder = URL.temporaryDirectory.appending(path: "EngineStoreTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "a.sqlite")
    try Data(repeating: 7, count: 100_000).write(to: url)
    #expect(throws: StoreError.damaged) { try SQLiteStore(url: url) }
    #expect(throws: StoreError.unavailable(14)) { try SQLiteStore(url: folder.appending(path: "b/c.sqlite")) }
}

@Test func tellsAValueThatCannotBeRead() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    try await library.store.database.write { try $0.execute(sql: "UPDATE document SET reasons = '?'") }
    #expect(throws: StoreError.damaged) { try library.store.document(id) }
}

@Test func tellsAValueThatIsRefused() async throws {
    let library = try TestLibrary(), id = try await library.addDocument()
    let page = PageText(page: 1, text: "a", source: .ocr)
    #expect(throws: StoreError.refused(19)) { try library.store.saveText([page, page], for: id) }
}

@Test func tellsAFullDisk() throws {
    let volume = try SmallVolume()
    defer { volume.eject() }
    let store = try SQLiteStore(url: volume.url.appending(path: "a.sqlite"))
    defer { try? store.close() }
    try volume.fill(leaving: 20_000)
    let folder = Folder(
        id: FolderID(), path: "A", fileID: nil, details: String(repeating: "x", count: 200_000), subfolderPerYear: false,
        isActive: true)
    #expect(throws: StoreError.noSpace) { try store.save(folder) }
    try volume.makeRoom()
    try store.save(folder)
}
