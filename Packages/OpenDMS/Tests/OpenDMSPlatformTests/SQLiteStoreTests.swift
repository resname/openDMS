import Foundation
import GRDB
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

private func document(_ location: Location, state: DocumentState = .filed, fileID: UInt64 = 1, sha256: String? = "ab") -> Document {
    Document(
        id: DocumentID(), state: state, location: location, originalName: "Scan.pdf", fileID: fileID, size: 5,
        sha256: sha256, reasons: [], metadata: nil, folderID: nil, receivedAt: Date(), filedAt: nil)
}

private func entry(
    _ document: Document?, to target: Location, folderID: FolderID? = nil, kind: JournalEntry.Kind = .filing
) -> JournalEntry {
    JournalEntry(
        id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: document?.id, folderID: folderID,
        source: document?.location ?? .library(path: "A"), target: target, fileID: .max, size: 5,
        sha256: document?.sha256, undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil)
}

@Test func keepsEveryFieldOfFoldersAndDocuments() throws {
    let library = try TestLibrary(), store = library.store
    var folder = library.a
    folder.path = "Beho\u{308}rden/Steuer"
    folder.fileID = .max
    folder.details = "Details"
    folder.subfolderPerYear = true
    folder.isActive = false
    folder.lostPath = "Alt/Behörden"
    try store.save(folder)
    #expect(try store.folders() == [folder, library.b])
    #expect(try store.folders()[0].path.unicodeScalars.elementsEqual("Beh\u{F6}rden/Steuer".unicodeScalars))

    var full = document(.folder(folder.id, path: "2025/Beho\u{308}rde.pdf"), state: .review, fileID: .max)
    full.reasons = [.contradictsPastFiling(usualFolder: library.b.id), .duplicate(of: DocumentID()), .damaged]
    full.metadata = DocumentMetadata(
        documentType: "Bescheid", sender: "Amt", date: CalendarDate(iso: "2025-02-03"), referenceYear: 2024,
        title: "Titel", tags: ["eins", "zwei"])
    full.folderID = folder.id
    full.filedAt = Date()
    let sparse = document(.inbox(name: "Scan.pdf"), state: .waitingForICloud, sha256: nil)
    let other = document(.library(path: "Alt/x.pdf"))
    for document in [full, sparse, other] {
        try store.save(document)
        #expect(try store.document(document.id) == document)
    }
    guard case .folder(_, let path) = try #require(try store.document(full.id)).location else { Issue.record(); return }
    #expect(path.unicodeScalars.elementsEqual("2025/Beh\u{F6}rde.pdf".unicodeScalars))
    full.metadata = nil
    full.reasons = []
    try store.save(full)
    #expect(try store.document(full.id) == full)
    #expect(try store.document(DocumentID()) == nil)
}

@Test func findsDocuments() throws {
    let library = try TestLibrary(), store = library.store
    let missing = document(.inbox(name: "a"), state: .missing, fileID: 7, sha256: "x")
    let current = document(.inbox(name: "b"), state: .filed, fileID: 7, sha256: "x")
    let newestButMissing = document(.inbox(name: "c"), state: .missing, fileID: 7, sha256: "y")
    for document in [missing, current, newestButMissing] { try store.save(document) }
    #expect(try store.document(fileID: 7) == current)
    #expect(try store.document(fileID: 8) == nil)
    #expect(try store.documents(sha256: "x") == [missing, current])
    #expect(try store.documents(in: [.missing]) == [missing, newestButMissing])
    #expect(try store.documents(in: []) == [])
}

@Test func keepsTheJournalInOrder() throws {
    let library = try TestLibrary(), store = library.store
    let first = document(.inbox(name: "a.pdf")), second = document(.inbox(name: "b.pdf"))
    try store.save(first)
    try store.save(second)
    let target = Location.folder(library.a.id, path: "x.pdf")
    let entries = try [first, second, first].map { try store.append(entry($0, to: target)) }
    #expect(entries.map(\.sequence) == entries.map(\.sequence).sorted() && Set(entries.map(\.sequence)).count == 3)
    #expect(try store.plannedEntries() == entries)
    #expect(try store.journal(for: first.id) == [entries[2], entries[0]])
    #expect(try store.journal(before: nil, limit: 2) == [entries[2], entries[1]])
    #expect(try store.journal(before: entries[1].sequence, limit: 5) == [entries[0]])
}

@Test func keepsWhatADocumentWasBeforeAMove() throws {
    let library = try TestLibrary(), filed = document(.folder(library.a.id, path: "x.pdf"))
    try library.store.save(filed)
    for metadata in [letterMetadata(), letterMetadata(sender: nil, date: nil, year: nil, tags: []), nil] {
        let plan = entry(filed, to: .folder(library.b.id, path: "x.pdf"), kind: .correction)
        let move = try library.store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: .correction, trigger: .user, documentID: filed.id, folderID: nil,
            source: plan.source, target: plan.target, fileID: 1, size: 5, sha256: "ab", undoes: nil,
            previousMetadata: metadata, state: .planned, createdAt: Date(), finishedAt: nil))
        let stored = try #require(try library.store.journal(for: filed.id).first)
        #expect(stored.id == move.id && stored.previousMetadata == metadata)
        try library.store.finish(move.id, state: .notMoved, document: nil, folder: nil)
    }
}

@Test func changesOnlyPlannedEntries() throws {
    let library = try TestLibrary(), store = library.store
    var file = document(.inbox(name: "a.pdf"))
    try store.save(file)
    let planned = try store.append(entry(file, to: .folder(library.a.id, path: "x.pdf")))
    let second = Location.folder(library.a.id, path: "x (2).pdf")
    try store.retarget(planned.id, to: second)
    #expect(try store.plannedEntries().first?.target == second)

    file.location = second
    try store.finish(planned.id, state: .done, document: file, folder: nil)
    let done = try #require(try store.journal(for: file.id).first)
    #expect(done.state == .done && done.target == second && done.finishedAt != nil)
    #expect(try store.document(file.id) == file)

    // All or nothing: the document must not change either.
    var other = file
    other.state = .missing
    #expect(throws: SQLiteStore.Failure.notPlanned) { try store.finish(planned.id, state: .failed, document: other, folder: nil) }
    #expect(throws: SQLiteStore.Failure.notPlanned) { try store.retarget(planned.id, to: .inbox(name: "y")) }
    #expect(throws: SQLiteStore.Failure.notPlanned) {
        try store.finish(JournalID(), state: .done, document: other, folder: nil)
    }
    #expect(try store.document(file.id) == file)
    #expect(try store.journal(for: file.id) == [done])
}

/// A move is checked once after the Mac was started again, however long ago it was.
@Test func notesFinishedMovesUntilTheyWereChecked() throws {
    let library = try TestLibrary(), store = library.store
    var file = document(.inbox(name: "a.pdf"))
    try store.save(file)
    let entries = try (1...3).map { try store.append(entry(file, to: .folder(library.a.id, path: "\($0).pdf"))) }
    for (entry, state) in zip(entries, [JournalEntry.State.done, .failed, .done]) {
        try store.finish(entry.id, state: state, document: nil, folder: nil)
    }
    #expect(try store.entriesToCheck().isEmpty)
    #expect(try library.reopenedStore().entriesToCheck().isEmpty)
    let later = try library.restartedStore()
    #expect(try later.entriesToCheck().map(\.id) == [entries[2].id, entries[0].id])

    let journal = try store.journal(for: file.id)
    file.state = .missing
    // The second one has no note, so nothing changes at all.
    #expect(throws: SQLiteStore.Failure.notToCheck) {
        try later.finishCheck(
            of: [entries[2].id], notMoved: [entries[2].id, entries[1].id], document: file, folders: [])
    }
    #expect(throws: SQLiteStore.Failure.notToCheck) {
        try later.finishCheck(of: [entries[2].id, entries[1].id], notMoved: [entries[2].id], document: file, folders: [])
    }
    #expect(try store.journal(for: file.id) == journal && store.document(file.id)?.state == .filed)
    #expect(try later.entriesToCheck().count == 2)

    try later.finishCheck(of: entries.map(\.id).filter { $0 != entries[1].id }, notMoved: [entries[2].id], document: file, folders: [])
    #expect(try later.entriesToCheck().isEmpty)
    #expect(try store.document(file.id) == file)
    var expected = journal
    expected[0].state = .notMoved
    #expect(try store.journal(for: file.id) == expected)
    // Without its note, an entry is closed for good.
    #expect(throws: SQLiteStore.Failure.notToCheck) {
        try later.finishCheck(of: [], notMoved: [entries[0].id], document: nil, folders: [])
    }
}

/// If nobody knows when a move was finished, or if the Mac was restarted, it has to be checked.
@Test func checksEverythingIfTheBootSessionIsUnknown() throws {
    let library = try TestLibrary(), url = library.root.appending(path: "database/openDMS.sqlite")
    let file = document(.inbox(name: "a.pdf"))
    try library.store.save(file)
    let unknown = try SQLiteStore(url: url, bootSession: nil)
    defer { try? unknown.close() }
    for store in [library.store, unknown] {
        let planned = try store.append(entry(file, to: .folder(library.a.id, path: "x.pdf")))
        try store.finish(planned.id, state: .done, document: nil, folder: nil)
    }
    #expect(try unknown.entriesToCheck().count == 2)
    #expect(try library.store.entriesToCheck().count == 1)
    #expect(try library.restartedStore().entriesToCheck().count == 2)
}

@Test func knowsTheBootSession() throws {
    let session = try #require(BootSession.current())
    #expect(UUID(uuidString: session) != nil && BootSession.current() == session)
}

/// Moves from before version 2 have no note, and everything else stays.
@Test func opensADatabaseOfVersion1() throws {
    let url = URL.temporaryDirectory.appending(path: "SQLiteStoreTests-\(UUID().uuidString).sqlite")
    defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path() + end) } }
    let old = try DatabasePool(path: url.path())
    try Schema.migrator.migrate(old, upTo: "v1")
    try old.write { db in
        try db.execute(sql: """
            INSERT INTO folder VALUES (1, '\(UUID())', 'A', NULL, '', 0, 1);
            INSERT INTO journal SELECT 1, '\(UUID())', 'folderRename', 'user', NULL, id, 'library', NULL, 'B', 'library', NULL,
                'A', 5, 0, NULL, NULL, 'done', 0, 0 FROM folder;
            """)
    }
    try old.close()
    let store = try SQLiteStore(url: url, bootSession: nil)
    defer { try? store.close() }
    #expect(try store.folders().map(\.path) == ["A"])
    #expect(try store.journal(before: nil, limit: 9).map(\.state) == [.done])
    #expect(try store.entriesToCheck().isEmpty)
}

@Test func neverDeletesFromTheJournal() throws {
    let library = try TestLibrary()
    _ = try library.store.append(entry(nil, to: .library(path: "C"), folderID: library.a.id, kind: .folderRename))
    let entries = try library.store.plannedEntries()
    #expect(entries.count == 1)
    for sql in ["DELETE FROM journal", "INSERT OR REPLACE INTO journal SELECT * FROM journal"] {
        #expect(throws: DatabaseError.self, "\(sql)") { try library.store.database.write { try $0.execute(sql: sql) } }
    }
    #expect(try library.store.plannedEntries() == entries)
}

/// Everything inside a renamed folder keeps a valid location, however it was described.
@Test func movesNestedFoldersAndDocumentsAlong() throws {
    let library = try TestLibrary(), store = library.store
    let nested = Folder(id: FolderID(), path: "A/N", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    let similar = Folder(id: FolderID(), path: "AN", fileID: nil, details: "", subfolderPerYear: false, isActive: true)
    try store.save(nested)
    try store.save(similar)
    let inNested = document(.folder(nested.id, path: "x.pdf")), viaOuter = document(.folder(library.a.id, path: "N/2025/y.pdf"))
    let viaLibrary = document(.library(path: "A/N/z.pdf")), outside = document(.library(path: "A/NN/z.pdf"))
    for document in [inNested, viaOuter, viaLibrary, outside] { try store.save(document) }

    func rename(_ folder: Folder, to path: String) throws {
        var folder = folder
        folder.path = path
        let planned = try store.append(entry(nil, to: .library(path: path), folderID: folder.id, kind: .folderRename))
        try store.finish(planned.id, state: .done, document: nil, folder: folder)
    }
    try rename(nested, to: "A/M")
    #expect(try store.document(inNested.id)?.location == .folder(nested.id, path: "x.pdf"))
    #expect(try store.document(viaOuter.id)?.location == .folder(nested.id, path: "2025/y.pdf"))
    #expect(try store.document(viaLibrary.id)?.location == .folder(nested.id, path: "z.pdf"))
    #expect(try store.document(outside.id)?.location == outside.location)
    try rename(library.a, to: "C")
    #expect(try store.folders().map(\.path) == ["C", "B", "C/M", "AN"])
    #expect(try store.document(outside.id)?.location == .folder(library.a.id, path: "NN/z.pdf"))
}

@Test func otherConnectionsSeeEveryCommittedEntry() throws {
    let library = try TestLibrary()
    let other = try library.reopenedStore()
    let file = document(.inbox(name: "a.pdf"))
    try library.store.save(file)
    for number in 1...20 {
        let planned = try library.store.append(entry(file, to: .folder(library.a.id, path: "\(number).pdf")))
        #expect(try other.plannedEntries() == [planned])
        try other.finish(planned.id, state: .done, document: nil, folder: nil)
        #expect(try library.store.plannedEntries().isEmpty)
    }
    #expect(try library.reopenedStore().journal(for: file.id).count == 20)
}

/// Another process, which shares nothing with this one but the file.
@Test func anotherProcessSeesACommittedEntry() throws {
    let library = try TestLibrary()
    let planned = try library.store.append(entry(nil, to: .library(path: "C"), folderID: library.a.id, kind: .folderRename))
    let process = Process(), output = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/sqlite3")
    process.arguments = [library.store.database.path, "SELECT lower(id) || state FROM journal"]
    process.standardOutput = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(text == planned.id.rawValue.uuidString.lowercased() + "planned\n")
}

@Test func writesThroughToTheDisk() throws {
    let library = try TestLibrary(), store = try SQLiteStore(url: library.databaseURL)
    defer { try? store.close() }
    let settings = try store.database.writeWithoutTransaction { db in
        try ["journal_mode", "synchronous", "fullfsync"].map { try String.fetchOne(db, sql: "PRAGMA \($0)") }
    }
    #expect(settings == ["wal", "2", "1"])
}

@Test func hasAllTablesAndAFullTextIndex() throws {
    let library = try TestLibrary()
    try library.store.database.write { db in
        for table in ["folder", "document", "document_text", "suggestion", "decision", "journal"] {
            #expect(try db.tableExists(table))
        }
        try db.execute(sql: "INSERT INTO document_search (rowid, text, title, sender, type, tags) VALUES (1, 'Müller', '', '', '', '')")
        #expect(try Int.fetchOne(db, sql: "SELECT rowid FROM document_search WHERE document_search MATCH 'muller'") == 1)
    }
}
