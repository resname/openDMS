import Foundation
import GRDB
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// A folder for databases of its own.
private final class Databases {
    private static let endings = ["", "-wal", "-shm"]
    private static let pageSize = 4096

    let folder: URL
    var url: URL { file() }
    let date = Date(timeIntervalSince1970: 1_798_800_000)
    let a = Folder(id: FolderID(), path: "A", fileID: .max - 1, details: "All about A", subfolderPerYear: true, isActive: true)
    let lost = Folder(
        id: FolderID(), path: "", fileID: 7, details: "B", subfolderPerYear: false, isActive: false, lostPath: "B")

    init(in parent: URL = .temporaryDirectory) throws {
        folder = parent.appending(path: "RepairTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    // MARK: Files

    func file(_ ending: String = "") -> URL { folder.appending(path: "openDMS.sqlite\(ending)") }
    func data(_ name: String = "openDMS.sqlite") throws -> Data { try Data(contentsOf: folder.appending(path: name)) }
    func allNames() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() }
    /// Without the logs, which SQLite can leave behind.
    func names() throws -> [String] { try allNames().filter { $0.hasSuffix(".sqlite") } }
    /// The index of the log is not the same after somebody has looked at the database.
    func contents() throws -> [String: Data] {
        Dictionary(uniqueKeysWithValues: try allNames().filter { !$0.hasSuffix("-shm") }.map { ($0, try data($0)) })
    }
    /// Everything is in the database then, as a backup can have it. Otherwise SQLite leaves much in the log.
    func closeWithoutLog(_ store: SQLiteStore) throws {
        try store.database.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        try store.close()
        try #require(try data("openDMS.sqlite-wal").isEmpty)
        removeLogs()
    }
    func removeLogs() { for ending in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: file(ending)) } }

    /// As the end of the app leaves them, with the newest changes in the log.
    func copy(from other: Databases) throws {
        for ending in Self.endings { try Data(contentsOf: other.file(ending)).write(to: file(ending)) }
    }

    // MARK: Content

    /// With two folders, many documents that have a text, and something in every other table.
    func fill(closing: Bool = true, documents: Int = 200) throws -> SQLiteStore {
        let store = try SQLiteStore(url: url)
        // Otherwise hundreds of writes wait for the disk, and these tests keep the threads that others need.
        try store.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = OFF") }
        defer { try? store.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") } }
        for folder in [a, lost] { try store.save(folder) }
        for number in 0..<documents { try add(number, to: store) }
        let first = try #require(try store.documents(in: [.filed]).first)
        let metadata = DocumentMetadata(documentType: "T", sender: "S", date: nil, referenceYear: 2026, title: "x", tags: ["y"])
        try store.save(StoredSuggestion(
            documentID: first.id, suggestion: nil, modelID: "m", promptVersion: "1", seconds: 1, createdAt: date))
        try store.save(Decision(
            documentID: first.id, folderID: a.id, metadata: metadata, folderCorrect: true, dateCorrect: true, senderCorrect: true,
            decidedAt: date))
        var undoes: JournalID?
        for kind in [JournalEntry.Kind.filing, .undo] {
            let entry = try store.append(JournalEntry(
                id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: first.id, folderID: nil, source: first.location,
                target: first.location, fileID: 1, size: 1, sha256: "x", undoes: undoes, state: .planned, createdAt: date, finishedAt: nil))
            if kind == .filing { try store.finish(entry.id, state: .done, document: nil, folder: nil) }
            try store.noteMoves([entry.id])
            undoes = entry.id
        }
        _ = try store.countAttempt(for: first.id)
        try store.save([WaitingFile(name: "w.pdf", fileID: 3, cause: .iCloud, since: date)])
        if closing { try closeWithoutLog(store) }
        return store
    }

    func add(_ number: Int, to store: SQLiteStore) throws {
        let id = DocumentID()
        try store.save(Document(
            id: id, state: .filed, location: .folder(a.id, path: "\(number).pdf"), originalName: "\(number).pdf",
            fileID: UInt64(number), size: 1, sha256: nil, reasons: [], metadata: nil, folderID: a.id, receivedAt: date, filedAt: date))
        try store.saveText([PageText(page: 1, text: String(repeating: "word\(number) ", count: 300), source: .ocr)], for: id)
    }

    /// Every row that the app has not built from others.
    static func rows(_ store: SQLiteStore) throws -> [String: [Row]] {
        try store.read { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'document_search%' AND name != 'document_word'
                    AND name NOT LIKE 'sqlite%' AND name != 'replacement'
                """)
            return Dictionary(uniqueKeysWithValues: try tables.map { ($0, try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY 1")) })
        }
    }

    // MARK: Damage

    /// Leaves the first pages alone, because the tables are described there, and with them the folders.
    func damage() throws {
        let size = try data().count
        try overwrite(from: size / 2, count: size / 2)
    }

    /// Some pages can be in the log as well, and are read from there.
    func damage(table: String) throws {
        let copy = try Databases()
        try data().write(to: copy.url)
        let pages = try DatabaseQueue(path: copy.url.path(percentEncoded: false)).read {
            try Int.fetchAll($0, sql: "SELECT pageno FROM dbstat WHERE name = ?", arguments: [table])
        }
        try #require(!pages.isEmpty)
        for page in pages { try overwrite(from: (page - 1) * Self.pageSize, count: Self.pageSize) }
    }

    /// Only the pages with this text.
    func damagePages(with text: String) throws {
        var content = try data()[...], count = 0
        while let range = content.range(of: Data(text.utf8)) {
            try overwrite(from: range.lowerBound / Self.pageSize * Self.pageSize, count: Self.pageSize)
            content = content[range.upperBound...]
            count += 1
        }
        try #require(count > 0)
    }

    private func overwrite(from offset: Int, count: Int) throws {
        let file = try FileHandle(forUpdating: url)
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: Data(repeating: 0xA5, count: count))
        try file.close()
    }

    // MARK: Opening

    func open() throws -> SQLiteStore { try SQLiteStore.open(at: url, now: date) }
    func setAside() throws -> SQLiteStore { try SQLiteStore.setAsideAndCreate(at: url, now: date) }

    func replacement(
        _ cause: DatabaseReplacement.Cause = .damaged, hasAllFolders: Bool = true, isRebuilt: Bool = false
    ) -> DatabaseReplacement {
        DatabaseReplacement(date: date, cause: cause, hasAllFolders: hasAllFolders, isRebuilt: isRebuilt)
    }
}

private let aside = "openDMS-damaged-2027-01-01.sqlite"

// MARK: Looking

@Test func opensADatabaseThatIsFine() throws {
    let databases = try Databases()
    try databases.open().close()
    #expect(try databases.names() == ["openDMS.sqlite"])
    _ = try databases.fill()
    let store = try databases.open()
    #expect(try store.folders() == [databases.a, databases.lost] && store.documents(in: [.filed]).count == 200)
    #expect(try store.replacement() == nil)
    try store.close()
}

/// Without its log, as a backup can leave it.
@Test(arguments: [false, true], [false, true]) func noticesADamagedDatabaseAndChangesNothing(isNoDatabase: Bool, hasLog: Bool) throws {
    let databases = try Databases()
    _ = try databases.fill()
    if hasLog { try databases.open().close() }
    if isNoDatabase { try Data(repeating: 0xA5, count: 20_000).write(to: databases.url) } else { try databases.damage() }
    let before = try databases.data()
    #expect(throws: StoreError.damaged) { try databases.open() }
    #expect(try databases.data() == before)
}

/// SQLite would take the file for a new database, and remove the log with everything in it.
@Test(arguments: [false, true]) func noticesThatOnlyTheLogIsLeft(isEmptyFile: Bool) throws {
    let source = try Databases(), databases = try Databases()
    let store = try source.fill(closing: false)
    try databases.copy(from: source)
    try store.close()
    let log = try databases.data("openDMS.sqlite-wal")
    #expect(log.count > 100_000)
    if isEmptyFile { try Data().write(to: databases.url) } else { try FileManager.default.removeItem(at: databases.url) }

    for _ in 0..<2 { #expect(throws: StoreError.damaged) { try databases.open() } }
    #expect(try databases.data("openDMS.sqlite-wal") == log)
    let new = try databases.setAside()
    #expect(try new.folders().isEmpty && new.replacement() == databases.replacement(hasAllFolders: false))
    try new.close()
    #expect(try databases.data("\(aside)-wal") == log)
}

/// The migrations would start from the beginning.
@Test func noticesThatTheListOfMigrationsIsGone() throws {
    for change in ["DELETE FROM grdb_migrations", "DROP TABLE grdb_migrations"] {
        let databases = try Databases(), store = try databases.fill(closing: false)
        try store.write { try $0.execute(sql: change) }
        try store.close()
        #expect(throws: StoreError.damaged) { try databases.open() }
        let new = try databases.setAside()
        #expect(try new.folders() == [databases.a, databases.lost])
        try new.close()
    }
}

/// An older app is started after a newer one.
@Test(arguments: [false, true]) func refusesADatabaseOfANewerVersion(hasLog: Bool) throws {
    let databases = try Databases(), source = try Databases()
    let store = try source.fill(closing: !hasLog)
    let newer = hasLog ? store : try SQLiteStore(url: source.url)
    try newer.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('later'); ALTER TABLE folder ADD COLUMN later TEXT") }
    if hasLog {
        try databases.copy(from: source)
        try newer.close()
    } else {
        try newer.close()
        try source.data().write(to: databases.url)
    }
    let before = try databases.data(), log = try? databases.data("openDMS.sqlite-wal")
    #expect(throws: StoreError.newerVersion) { try databases.open() }
    #expect(throws: StoreError.newerVersion) { try databases.setAside() }
    #expect(try databases.data() == before && databases.names() == ["openDMS.sqlite"])
    if hasLog { #expect(try databases.data("openDMS.sqlite-wal") == log) }
}

/// Or the very first start was interrupted. The app can tell, because it knows if a library was chosen.
@Test(arguments: [false, true]) func saysThatTheDatabaseWasEmpty(hasHeader: Bool) throws {
    let databases = try Databases()
    if hasHeader {
        let queue = try DatabaseQueue(path: databases.url.path(percentEncoded: false))
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA user_version = 1") }
        try queue.close()
    } else {
        try Data().write(to: databases.url)
    }
    for _ in 0..<2 {
        let store = try databases.open()
        #expect(try store.folders().isEmpty && store.replacement() == databases.replacement(.empty, hasAllFolders: false))
        try store.close()
    }
}

@Test func passesOnThatItCannotBeClosed() throws {
    let databases = try Databases(), store = try databases.fill(closing: false)
    let statement = try store.database.writeWithoutTransaction { db in
        let statement = try db.makeStatement(sql: "SELECT * FROM document")
        _ = try Row.fetchCursor(statement).next()
        return statement
    }
    #expect(throws: (any Error).self) { try store.close() }
    withExtendedLifetime(statement) {}
}

// MARK: Replacing

@Test func keepsTheDamagedDatabaseAndSavesTheFolders() throws {
    let databases = try Databases()
    for name in [aside, "openDMS-damaged-2027-01-01 (2).sqlite"] {
        _ = try databases.fill()
        try databases.damage()
        let before = try databases.data()
        let store = try databases.setAside()
        #expect(try store.folders() == [databases.a, databases.lost] && store.replacement() == databases.replacement())
        #expect(try store.documents(in: Set(DocumentState.allCases)).isEmpty && store.journal(before: nil, limit: 1).isEmpty)
        #expect(try store.decisions().isEmpty && databases.data(name) == before)
        try store.close()
        try databases.open().close()
        // For the second round.
        try FileManager.default.removeItem(at: databases.url)
        databases.removeLogs()
    }
    #expect(try databases.names() == ["openDMS-damaged-2027-01-01 (2).sqlite", aside])
}

@Test func keepsAFileThatIsNoDatabase() throws {
    let databases = try Databases(), garbage = Data(repeating: 0xA5, count: 20_000)
    try garbage.write(to: databases.url)
    let store = try databases.setAside()
    #expect(try store.folders().isEmpty && databases.data(aside) == garbage)
    #expect(try store.replacement() == databases.replacement(hasAllFolders: false))
    try store.close()
}

@Test func createsADatabaseIfThereIsNone() throws {
    let databases = try Databases(), store = try databases.setAside()
    #expect(try store.folders().isEmpty && store.replacement() == nil)
    try store.close()
    #expect(try databases.names() == ["openDMS.sqlite"])
}

/// The app asks for it by mistake, or a second time.
@Test func doesNotReplaceADatabaseThatIsFine() throws {
    let databases = try Databases()
    _ = try databases.fill()
    let store = try databases.setAside()
    #expect(try store.documents(in: [.filed]).count == 200 && store.replacement() == nil)
    try store.close()
    #expect(try databases.names() == ["openDMS.sqlite"])
}

/// SQLite finds nothing wrong with it, but the app cannot use it.
@Test func replacesADatabaseWithAnUnreadableValue() throws {
    let databases = try Databases(), store = try databases.fill(closing: false)
    try store.write { try $0.execute(sql: "UPDATE document SET state = 'x' WHERE file_id = 5") }
    #expect(throws: StoreError.damaged) { try store.documents(sha256: "") + [#require(try store.document(fileID: 5))] }
    try store.close()
    let new = try databases.setAside()
    #expect(try new.folders() == [databases.a, databases.lost] && new.replacement() == databases.replacement())
    try new.close()
}

/// The app stops with an error, and SQLite finds nothing wrong. Without a replacement, there would be no
/// way out.
@Test(arguments: [
    "DROP TABLE attempt", "DROP TABLE noted_move", "DROP TABLE finished_move", "DROP TABLE suggestion", "DROP TABLE document_search",
    "DROP TRIGGER journal_is_never_deleted", "UPDATE suggestion SET answer = 'x'",
])
func replacesADatabaseThatTheAppCannotUse(change: String) throws {
    let databases = try Databases(), store = try databases.fill(closing: false, documents: 20)
    try store.write { try $0.execute(sql: change) }
    try store.close()
    let new = try databases.setAside()
    // Nothing that is missing was data.
    let isNothingLost = change.contains("document_search") || change.contains("TRIGGER")
    #expect(try new.folders() == [databases.a, databases.lost])
    #expect(try new.replacement() == databases.replacement(isNothingLost ? .damagedSearchIndex : .damaged, isRebuilt: isNothingLost))
    try new.close()
    let again = try databases.setAside()
    #expect(try again.replacement()?.cause == (isNothingLost ? .damagedSearchIndex : .damaged))
    try again.close()
    #expect(try databases.names().count == 2)
}

/// Nothing says that it is damaged, so it stays where it is.
@Test func changesNothingIfTheDatabaseCannotBeReached() throws {
    let databases = try Databases()
    _ = try databases.fill()
    try databases.damage()
    let before = try databases.contents(), path = databases.url.path(percentEncoded: false)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
    #expect(throws: StoreError.unavailable(14)) { try databases.open() }
    #expect(throws: StoreError.unavailable(14)) { try databases.setAside() }
    #expect(throws: DatabaseError.self) { try SQLiteStore.readableFolders(at: databases.url) }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    #expect(try databases.contents() == before)
}

@Test func changesNothingIfTheDiskIsFull() throws {
    let volume = try SmallVolume()
    defer { volume.eject() }
    let source = try Databases(), databases = try Databases(in: volume.url)
    _ = try source.fill(documents: 5)
    try source.damage(table: "journal")
    try source.data().write(to: databases.url)
    let before = try databases.contents()
    try volume.fill(leaving: 30_000)
    #expect(throws: StoreError.noSpace) { try databases.setAside() }
    #expect(try databases.data() == before["openDMS.sqlite"] && databases.names() == ["openDMS.sqlite"])
    try volume.makeRoom()
    let new = try databases.setAside()
    #expect(try new.folders() == [source.a, source.lost] && databases.data(aside) == before["openDMS.sqlite"])
    try new.close()
}

/// A page in the middle of the list cannot be read, or one value.
@Test(arguments: [false, true]) func savesTheFoldersAroundTheDamage(isOnePage: Bool) throws {
    let databases = try Databases(), store = try SQLiteStore(url: databases.url)
    let folders = (1...100).map { number in
        Folder(
            id: FolderID(), path: "F\(number)", fileID: nil, details: "<\(number)>" + String(repeating: "x", count: 500),
            subfolderPerYear: false, isActive: true)
    }
    for folder in folders { try store.save(folder) }
    if !isOnePage { try store.write { try $0.execute(sql: "UPDATE folder SET id = 'x' WHERE number = 50") } }
    try databases.closeWithoutLog(store)
    if isOnePage { try databases.damagePages(with: "<50>") }

    let new = try databases.setAside(), saved = try new.folders()
    #expect(saved == folders.filter(saved.contains) && !saved.contains(folders[49]))
    #expect(saved.count >= (isOnePage ? 90 : 99) && saved.first == folders.first && saved.last == folders.last)
    #expect(try new.replacement() == databases.replacement(hasAllFolders: false))
    try new.close()
}

/// The newest changes are in a second file until SQLite moves them into the first one.
@Test func keepsTheNewestChangesOfTheDamagedDatabase() throws {
    let source = try Databases(), databases = try Databases()
    let store = try source.fill(closing: false)
    try store.write { try $0.execute(sql: "UPDATE document SET state = 'x' WHERE file_id = 5") }
    try databases.copy(from: source)
    try store.close()
    let log = try databases.data("openDMS.sqlite-wal")
    #expect(log.count > 100_000)

    let new = try databases.setAside()
    #expect(try new.folders() == [source.a, source.lost])
    try new.close()
    #expect(try databases.data("\(aside)-wal") == log)
    let old = try SQLiteStore(url: databases.folder.appending(path: aside))
    #expect(try old.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM document") } == 200)
    try old.close()
    let again = try databases.open()
    #expect(try again.documents(in: [.filed]).isEmpty)
    try again.close()
}

/// The largest part of the file, and the only one that can be built again.
@Test(arguments: ["document_search_data", "document_search_content", "document_search_docsize"])
func buildsOnlyTheSearchIndexAgain(damaged: String) async throws {
    let databases = try Databases(), store = try databases.fill(closing: false)
    let rows = try Databases.rows(store), last = try store.journal(before: nil, limit: 1).first
    try databases.closeWithoutLog(store)
    try databases.damage(table: damaged)
    let before = try databases.data()
    #expect(throws: StoreError.damaged) { try databases.open() }

    let new = try databases.setAside()
    #expect(try Databases.rows(new) == rows && databases.data(aside) == before)
    #expect(try new.replacement() == databases.replacement(.damagedSearchIndex, isRebuilt: true))
    #expect(try await new.search("word57", limit: 5).count == 1)
    // No number of the journal is used twice.
    var entry = try #require(last)
    entry = try new.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .correction, trigger: .user, documentID: entry.documentID, folderID: nil,
        source: entry.source, target: entry.target, fileID: 1, size: 1, sha256: nil, undoes: nil, state: .planned,
        createdAt: databases.date, finishedAt: nil))
    #expect(try entry.sequence > #require(last).sequence)
    try new.close()
    try databases.open().close()
}

/// The files still have them, so `readTexts` reads them again. Nothing else is lost because of one page.
@Test(arguments: [false, true]) func keepsTheHistoryIfOnlyTextsAreDamaged(isOneValue: Bool) async throws {
    let databases = try Databases(), store = try databases.fill(closing: false, documents: 60)
    if isOneValue { try store.write { try $0.execute(sql: "UPDATE document_text SET source = 'x' WHERE text LIKE 'word57 %'") } }
    var rows = try Databases.rows(store)
    try databases.closeWithoutLog(store)
    if !isOneValue { try databases.damage(table: "document_text") }
    let before = try databases.data()
    let new = try databases.setAside()
    rows["document_text"] = []
    #expect(try Databases.rows(new) == rows && databases.data(aside) == before)
    #expect(try new.replacement() == databases.replacement(.damagedSearchIndex, isRebuilt: true))
    #expect(try new.documentsWithoutText(after: nil, limit: .max).count == 60)
    #expect(try await new.search("word57", limit: 5).isEmpty)
    try new.close()
}

/// A part of the history is worse than none, see `setAsideAndCreate`.
@Test(arguments: ["document", "suggestion", "journal", "decision"])
func takesOverNothingElseIfMoreIsDamaged(damaged: String) throws {
    let databases = try Databases()
    _ = try databases.fill()
    try databases.damage(table: "document_search_data")
    try databases.damage(table: damaged)
    let new = try databases.setAside()
    #expect(try new.folders() == [databases.a, databases.lost] && new.replacement() == databases.replacement())
    let rows = try Databases.rows(new).filter { !$0.value.isEmpty }
    #expect(Set(rows.keys) == ["folder", "grdb_migrations"])
    try new.close()
}

// MARK: What the user has to know

@Test func remembersTheReplacementUntilTheUserKnowsAndTheIndexIsBuilt() throws {
    for isConfirmedFirst in [false, true] {
        let databases = try Databases()
        _ = try databases.fill()
        try databases.damage()
        try databases.setAside().close()
        for isFirst in [true, false] {
            let store = try databases.open()
            #expect(try store.replacement() == databases.replacement(isRebuilt: !isFirst && !isConfirmedFirst))
            if isFirst == isConfirmedFirst { try store.confirmReplacement() } else { try store.finishRebuild() }
            try store.close()
        }
        let store = try databases.open()
        #expect(try store.replacement() == nil)
        try store.close()
    }
}

/// It is damaged again before the user has added the folders that were lost.
@Test(arguments: [false, true]) func doesNotForgetAnEarlierReplacement(isOnlySearchIndex: Bool) throws {
    let databases = try Databases()
    try Data(repeating: 0xA5, count: 20_000).write(to: databases.url)
    try databases.setAside().close()
    _ = try databases.fill()
    if isOnlySearchIndex { try databases.damage(table: "document_search_data") } else { try databases.damage() }
    let store = try databases.setAside()
    #expect(try store.folders() == [databases.a, databases.lost])
    #expect(try store.replacement() == databases.replacement(hasAllFolders: false))
    try store.close()
}

// MARK: Interruptions

private enum Condition: CaseIterable { case damaged, onlySearchIndex, noFile, emptyFile, nothing }

/// The app ends after any step. The damaged database and its log are complete at every moment, next to
/// each other, nothing of them is removed before the same content is on the disk somewhere else, and
/// the next start knows what has happened.
@Test(arguments: Condition.allCases) private func neverLosesTheDamagedDatabase(condition: Condition) throws {
    struct Crash: Error {}
    let source = try Databases()
    _ = try source.fill(documents: 100)
    let store = try SQLiteStore(url: source.url)
    try source.add(100, to: store)
    defer { try? store.close() }
    var steps = 0, isFinished = false
    while !isFinished {
        let databases = try Databases()
        switch condition {
        case .nothing: try Data().write(to: databases.url)
        case .damaged, .onlySearchIndex, .noFile, .emptyFile:
            try databases.copy(from: source)
            #expect(try databases.data("openDMS.sqlite-wal").count > 1000)
        }
        switch condition {
        case .damaged: try databases.damage()
        case .onlySearchIndex: try databases.damage(table: "document_search_data")
        case .noFile: try FileManager.default.removeItem(at: databases.url)
        case .emptyFile: try Data().write(to: databases.url)
        case .nothing: break
        }
        // SQLite can build the index of the log again.
        let old = ["", "-wal"].compactMap { ending in
            (try? databases.data("openDMS.sqlite\(ending)")).flatMap { $0.isEmpty ? nil : (ending: ending, data: $0) }
        }
        func complete() throws -> [String] {
            let names = Set(try databases.allNames().map { $0.replacing(/-(wal|shm)$/, with: "") })
            return names.filter { name in old.allSatisfy { (try? databases.data(name + $0.ending)) == $0.data } }.sorted()
        }
        var count = 0, synced: [Data] = []
        func step(_ step: SQLiteStore.RepairStep) throws {
            switch step {
            case .synced(let file): synced.append(try Data(contentsOf: file))
            case .willRemove(let file): #expect(try synced.contains(Data(contentsOf: file)), "removes \(file.lastPathComponent)")
            case .moved: break
            }
            #expect(try !complete().isEmpty, "after step \(count)")
            if count == steps { throw Crash() }
            count += 1
        }
        do {
            try SQLiteStore.setAsideAndCreate(at: databases.url, now: databases.date, step: step).close()
            isFinished = true
        } catch is Crash {}

        // What the next starts do. The new one can have its place already, or get it now.
        let isLost = [.noFile, .emptyFile, .nothing].contains(condition)
        for _ in 0..<2 {
            let next: SQLiteStore
            do { next = try databases.open() } catch StoreError.damaged { next = try databases.setAside() }
            #expect(try next.folders() == (isLost ? [] : [source.a, source.lost]), "after step \(steps)")
            #expect(try next.documents(in: [.filed]).count == (condition == .onlySearchIndex ? 101 : 0), "after step \(steps)")
            let expected = switch condition {
            case .nothing: databases.replacement(.empty, hasAllFolders: false)
            case .onlySearchIndex: databases.replacement(.damagedSearchIndex, isRebuilt: true)
            default: databases.replacement(hasAllFolders: !isLost)
            }
            #expect(try next.replacement() == expected, "after step \(steps)")
            try next.close()
        }
        #expect(try complete().contains { $0.contains("-damaged-") }, "after step \(steps)")
        #expect(try databases.names().filter { !$0.contains("-damaged-") } == ["openDMS.sqlite"], "after step \(steps)")
        steps += 1
    }
    #expect(steps > (condition == .damaged || condition == .onlySearchIndex ? 6 : 3))
}

/// Nobody knows where this log belongs, so it is kept as well.
@Test func keepsALogWithoutACopy() throws {
    let databases = try Databases()
    _ = try databases.fill()
    try FileManager.default.moveItem(at: databases.url, to: databases.folder.appending(path: "openDMS-new.sqlite"))
    let log = Data("the only one".utf8)
    try log.write(to: databases.file("-wal"))
    try databases.open().close()
    #expect(try databases.data("\(aside)-wal") == log)
}

/// The app ended after the damaged database got its new name, and before the new one had its place.
@Test func finishesAnInterruptedReplacement() throws {
    let databases = try Databases(), other = try Databases()
    _ = try databases.fill()
    try databases.damage()
    try databases.setAside().close()
    try FileManager.default.moveItem(at: databases.url, to: databases.folder.appending(path: "openDMS-new.sqlite"))
    // Changes of the damaged one. They must not get into the new one.
    let store = try other.fill(closing: false)
    try other.data("openDMS.sqlite-wal").write(to: databases.file("-wal"))
    try store.close()

    let new = try databases.open()
    #expect(try new.folders() == [databases.a, databases.lost] && new.documents(in: [.filed]).isEmpty)
    try new.close()
    #expect(try databases.names() == [aside, "openDMS.sqlite"])
}

/// It ended before that. The damaged one is still there, and the unfinished new one does not matter.
@Test(arguments: ["openDMS-new.sqlite", "openDMS-unfinished.sqlite"])
func startsAnInterruptedReplacementAgain(unfinished: String) throws {
    let databases = try Databases()
    _ = try databases.fill()
    try databases.damage()
    try Data("unfinished".utf8).write(to: databases.folder.appending(path: unfinished))
    #expect(throws: StoreError.damaged) { try databases.open() }
    try databases.setAside().close()
    #expect(try databases.names() == [aside, "openDMS.sqlite"])
}
