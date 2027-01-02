import Darwin
import Foundation
import GRDB
import OpenDMSCore

// MARK: Opening

extension SQLiteStore {
    /// Opens or creates the database, and looks first if it can be read completely. Ask `replacement`
    /// after that, also if nothing was wrong this time.
    ///
    /// A damaged one is not changed. Then stop everything, tell the user, and call `setAsideAndCreate`.
    /// If nothing at all is in the file, there is nothing to ask about, and a new one takes its place.
    ///
    /// - Throws: `StoreError`, and `.damaged` also if only a part cannot be read. One thing goes
    ///   unnoticed: SQLite takes the log of the newest changes only as far as it is intact.
    public static func open(at url: URL) throws -> SQLiteStore { try open(at: url, now: Date()) }

    /// Keeps the damaged database as `openDMS-damaged-<date>.sqlite` next to it, and creates a new one.
    /// `replacement` says what is lost.
    ///
    /// If only the search index or the texts are damaged, the new one gets everything else, and a new
    /// index. `Librarian.readTexts` reads texts again that are missing then. This takes about half a
    /// minute for 20,000 documents. Otherwise it gets the folders that can still be read, and
    /// `Librarian.rebuildIndex` adds the documents. Nothing else is taken over then: whether a decision
    /// counts depends on the document and its whole journal. With a part of them, the app could learn
    /// from a decision that the user has undone, or file alone without a reason.
    ///
    /// - Parameter url: Nobody may use this database anymore, see `close`. If it turns out to be fine, it
    ///   is only opened. If this is interrupted, `open` finds the damaged or the new one.
    /// - Throws: `StoreError`. Nothing is lost then, and it can be called again.
    public static func setAsideAndCreate(at url: URL, now: Date = Date()) throws -> SQLiteStore {
        try open(at: url, now: now, replacesDamaged: true)
    }

    /// What can be between two ends of the app. Tests let it end after each one.
    enum RepairStep {
        /// This file and its name are on the disk, also after a power failure.
        case synced(URL)
        case moved(URL)
        case willRemove(URL)
    }

    static func setAsideAndCreate(at url: URL, now: Date, step: (RepairStep) throws -> Void) throws -> SQLiteStore {
        try open(at: url, now: now, replacesDamaged: true, step: step)
    }

    static func open(
        at url: URL, now: Date, replacesDamaged: Bool = false, step: (RepairStep) throws -> Void = { _ in }
    ) throws -> SQLiteStore {
        do {
            try finishReplacement(at: url, now: now, step)
            switch try condition(at: url) {
            case .fine:
                let store = try SQLiteStore(url: url)
                // Reading everything takes too long for every start.
                if try !replacesDamaged || store.canReadEverything() { return store }
                try store.close()
                try replaceDamaged(url, now: now, step)
            case .absent:
                // Not in its place, where it would look like a lost one after an interruption.
                try replace(url, now: now, step) { _ in }
            case .empty:
                try replace(url, now: now, step) { try $0.note(.empty, hasAllFolders: false, now) }
            case .damaged:
                guard replacesDamaged else { throw StoreError.damaged }
                try replaceDamaged(url, now: now, step)
            }
        } catch {
            throw publicError(error)
        }
        return try SQLiteStore(url: url)
    }
}

// MARK: Looking

extension SQLiteStore {
    private enum Condition { case fine, absent, empty, damaged }

    /// Changes nothing, and throws if nobody can say.
    private static func condition(at url: URL) throws -> Condition {
        let hasLog = try size(of: other(url, "-wal")) ?? 0 > 0
        guard let size = try size(of: url), size > 0 else {
            return hasLog ? .damaged : try self.size(of: url) == nil ? .absent : .empty
        }
        do {
            return try look(at: url) { db in
                let isEmpty = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master") == 0
                if isEmpty { return hasLog ? .damaged : .empty }
                if try Schema.migrator.hasBeenSuperseded(db) { throw StoreError.newerVersion }
                // The migrations would start from the beginning.
                if try Schema.migrator.appliedIdentifiers(db).isEmpty { return .damaged }
                return try String.fetchOne(db, sql: "PRAGMA quick_check(1)") == "ok" ? .fine : .damaged
            }
        } catch where isDamage(error) {
            return .damaged
        }
    }

    /// Any other error says nothing about the content. Without its description, a table does not exist.
    private static func isDamage(_ error: any Error) -> Bool {
        switch publicError(error) as? StoreError {
        case .damaged, .refused: true
        default: false
        }
    }

    /// Changes neither the database nor its log.
    private static func look<Value>(at url: URL, _ work: (Database) throws -> Value) throws -> Value {
        // SQLite would take it for a new database, and remove the log with everything in it.
        guard try size(of: url) ?? 0 > 0 else { throw StoreError.damaged }
        var configuration = Configuration()
        // Closing it would move the log into the database. Without a log, SQLite refuses to open it
        // read-only, and there is nothing to move.
        configuration.readonly = try size(of: other(url, "-wal")) != nil
        configuration.busyMode = .timeout(10)
        return try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration).read(work)
    }

    /// SQLite does not know which tables the app needs, and which values it understands.
    private func canReadEverything() throws -> Bool {
        do {
            let names = "SELECT name FROM sqlite_master", complete = try DatabaseQueue()
            try Schema.migrator.migrate(complete)
            guard try read({ db in
                try String.fetchSet(db, sql: names).isSuperset(of: complete.read { try String.fetchSet($0, sql: names) })
                    && String.fetchOne(db, sql: "PRAGMA integrity_check(1)") == "ok"
            }) else { return false }
            _ = try (folders(), entries(""), decisions(), waitingFiles())
            for document in try read({ try Self.documents($0, "") }) {
                _ = try (text(of: document.id), latestSuggestion(for: document.id))
            }
            return true
        } catch where Self.isDamage(error) {
            return false
        }
    }

    /// `FolderService.refresh` compares them with the disk before they are used.
    ///
    /// - Returns: As many as possible, and whether these are all.
    static func readableFolders(at url: URL) throws -> (folders: [Folder], areAll: Bool) {
        var folders: [Folder] = [], areAll = false
        do {
            try look(at: url) { db in
                areAll = try isIntact("folder", db)
                let statement = try db.makeStatement(sql: "SELECT * FROM folder WHERE number = ?")
                // One by one, because there can be others behind a page that cannot be read. They are
                // numbered from 1, and no list is that long.
                for number in 1...10_000 {
                    do {
                        guard let row = try Row.fetchOne(statement, arguments: [number]) else { continue }
                        let folder = try folder(row)
                        guard !folder.path.isEmpty || !folder.isActive else { throw StoreError.damaged }
                        folders.append(folder)
                    } catch where isDamage(error) {
                        areAll = false
                    }
                }
            }
        } catch where isDamage(error) {
            areAll = false
        }
        return (folders, areAll)
    }

    /// With its indexes.
    private static func isIntact(_ table: String, _ db: Database) throws -> Bool {
        try String.fetchOne(db, sql: "PRAGMA integrity_check(\(table))") == "ok"
    }
}

// MARK: The new database

extension SQLiteStore {
    private static func replaceDamaged(_ url: URL, now: Date, _ step: (RepairStep) throws -> Void) throws {
        do {
            try replace(url, now: now, step) { new in
                try copyAll(from: url, to: new)
                // If the user does not know about an earlier loss yet, that one is worse.
                if try new.replacement() == nil { try new.note(.damagedSearchIndex, hasAllFolders: true, now) }
            }
        } catch StoreError.damaged {
            try replace(url, now: now, step) { new in
                let (folders, areAll) = try readableFolders(at: url)
                for folder in folders { try new.save(folder) }
                // The user may have to add folders since an earlier loss.
                var earlier: DatabaseReplacement?
                do { earlier = try look(at: url, replacement) } catch where isDamage(error) {}
                try new.note(.damaged, hasAllFolders: areAll && earlier?.hasAllFolders != false, now)
            }
        }
    }

    /// Everything but the search index, which is built from it. The texts are left out if one of them
    /// cannot be read: the files still have them, and nobody would notice that a part is missing.
    ///
    /// - Throws: `.damaged` if anything cannot be read.
    private static func copyAll(from url: URL, to new: SQLiteStore) throws {
        do {
            try look(at: url) { old in
                guard try Schema.migrator.hasCompletedMigrations(old) else { throw StoreError.damaged }
                try new.write { db in
                    try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
                    let tables = try String.fetchAll(db, sql: """
                        SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'document_search%'
                            AND name NOT LIKE 'sqlite_%' AND name NOT IN ('document_word', 'grdb_migrations')
                        """)
                    for table in tables {
                        do {
                            try db.inSavepoint {
                                try copy(table, from: old, to: db)
                                return .commit
                            }
                        } catch where table == "document_text" && isDamage(error) {}
                    }
                    for document in try documents(db, "") { try index(document.id, db) }
                }
            }
        } catch where isDamage(error) {
            throw StoreError.damaged
        }
        guard try new.canReadEverything() else { throw StoreError.damaged }
    }

    private static func copy(_ table: String, from old: Database, to new: Database) throws {
        guard try isIntact(table, old) else { throw StoreError.damaged }
        let rows = try Row.fetchCursor(old, sql: "SELECT * FROM \(table)")
        while let row = try rows.next() {
            if table == "document_text" { _ = try page(row) }
            let places = Array(repeating: "?", count: row.count).joined(separator: ", ")
            try new.cachedStatement(sql: "INSERT INTO \(table) VALUES (\(places))")
                .execute(arguments: StatementArguments(Array(row.databaseValues)))
        }
    }

    /// Puts a new database in the place of this one, which is kept with its log.
    ///
    /// - Parameter fill: Gets the new one before it has its place.
    private static func replace(
        _ url: URL, now: Date, _ step: (RepairStep) throws -> Void, _ fill: (SQLiteStore) throws -> Void
    ) throws {
        let unfinished = sibling(of: url, "-unfinished"), new = replacement(for: url)
        for file in files(of: new) + files(of: unfinished) { try removeUnfinished(file) }
        do {
            try create(unfinished, fill)
        } catch {
            // The disk can be full because of them.
            for file in files(of: unfinished) { try? removeUnfinished(file) }
            throw error
        }
        // Nothing unfinished ever has this name: without the old database, it gets its place.
        try move(unfinished, to: new, step)

        // First copies of the log, then the old database, then the new one. At no time is there a new
        // database next to the log of the old one, or an old one without its log.
        if try size(of: url) != nil {
            let damaged = try damagedName(for: url, now: now)
            for (log, copy) in zip(files(of: url), files(of: damaged)).dropFirst() where try size(of: log) != nil {
                try FileManager.default.copyItem(at: log, to: copy)
                guard isSame(log, copy) else { throw StoreError.unavailable(EIO) }
                try sync(copy, step)
            }
            try move(url, to: damaged, step)
        }
        try finishReplacement(at: url, now: now, step)
    }

    /// All of it has to be in the one file that gets its place later.
    private static func create(_ url: URL, _ fill: (SQLiteStore) throws -> Void) throws {
        let store = try SQLiteStore(url: url)
        defer { try? store.close() }
        try fill(store)
        try store.database.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
        try store.close()
        guard try size(of: other(url, "-wal")) ?? 0 == 0 else { throw StoreError.unavailable(EBUSY) }
        for file in files(of: url).dropFirst() { try removeUnfinished(file) }
    }

    /// Only for a new database that nobody has used yet.
    private static func removeUnfinished(_ file: URL) throws {
        if try size(of: file) != nil { try FileManager.default.removeItem(at: file) }
    }

    /// If the old database is out of the way, and the new one does not have its place yet.
    private static func finishReplacement(at url: URL, now: Date, _ step: (RepairStep) throws -> Void) throws {
        let new = replacement(for: url)
        guard try size(of: url) == nil, try size(of: new) != nil else { return }
        let damaged = try damagedName(for: url, now: now)
        for (log, ending) in zip(files(of: url), endings).dropFirst() where try size(of: log) != nil {
            let folder = url.deletingLastPathComponent()
            let copy = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.contains("-damaged-") && $0.lastPathComponent.hasSuffix(ending) && isSame(log, $0) }
            if let copy {
                // Once more, because the app can have ended before.
                try sync(copy, step)
                try step(.willRemove(log))
                try FileManager.default.removeItem(at: log)
            } else {
                try move(log, to: other(damaged, ending), step)
            }
        }
        try move(new, to: url, step)
    }
}

// MARK: What the user has to know

extension SQLiteStore {
    /// Before the new database gets its place, so that nobody can forget it.
    private func note(_ cause: DatabaseReplacement.Cause, hasAllFolders: Bool, _ now: Date) throws {
        try write { db in
            try Self.insert(into: "replacement", [
                "replaced_at": now.timeIntervalSinceReferenceDate, "cause": cause.rawValue, "has_all_folders": hasAllFolders,
                "is_rebuilt": cause == .damagedSearchIndex, "is_confirmed": false,
            ], db)
        }
    }

    public func replacement() throws -> DatabaseReplacement? { try read(Self.replacement) }

    private static func replacement(_ db: Database) throws -> DatabaseReplacement? {
        try Row.fetchOne(
            db, sql: "SELECT * FROM replacement WHERE NOT (is_rebuilt AND is_confirmed) ORDER BY number DESC LIMIT 1"
        ).map { row in
            DatabaseReplacement(
                date: Date(timeIntervalSinceReferenceDate: try row.value("replaced_at")), cause: try row.value("cause"),
                hasAllFolders: try row.value("has_all_folders"), isRebuilt: try row.value("is_rebuilt"))
        }
    }

    public func finishRebuild() throws { try write { try $0.execute(sql: "UPDATE replacement SET is_rebuilt = 1") } }

    public func confirmReplacement() throws { try write { try $0.execute(sql: "UPDATE replacement SET is_confirmed = 1") } }
}

// MARK: Files

extension SQLiteStore {
    /// The database with its log of the newest changes, and an index of the log that SQLite can build again.
    private static func files(of url: URL) -> [URL] { endings.map { other(url, $0) } }
    private static let endings = ["", "-wal", "-shm"]

    private static func other(_ url: URL, _ ending: String) -> URL {
        url.deletingLastPathComponent().appending(path: url.lastPathComponent + ending)
    }

    private static func replacement(for url: URL) -> URL { sibling(of: url, "-new") }

    private static func sibling(of url: URL, _ ending: String) -> URL {
        let name = url.deletingPathExtension().lastPathComponent + ending
        return url.deletingLastPathComponent().appending(path: name).appendingPathExtension(url.pathExtension)
    }

    /// `nil` if there is no such file. Throws if nobody can say.
    private static func size(of url: URL) throws -> Int64? {
        var status = stat()
        if stat(url.path(percentEncoded: false), &status) == 0 { return status.st_size }
        guard errno == ENOENT else { throw StoreError.unavailable(errno) }
        return nil
    }

    /// Nothing has this name yet, not even a log.
    private static func damagedName(for url: URL, now: Date) throws -> URL {
        let date = now.formatted(.iso8601.year().month().day())
        var number = 1, name: URL
        repeat {
            name = sibling(of: url, "-damaged-\(date)" + (number == 1 ? "" : " (\(number))"))
            number += 1
        } while try files(of: name).contains { try size(of: $0) != nil }
        return name
    }

    private static func isSame(_ a: URL, _ b: URL) -> Bool {
        FileManager.default.contentsEqual(atPath: a.path(percentEncoded: false), andPath: b.path(percentEncoded: false))
    }

    private static func move(_ old: URL, to new: URL, _ step: (RepairStep) throws -> Void) throws {
        try FileManager.default.moveItem(at: old, to: new)
        try step(.moved(new))
        try sync(new, step)
    }

    /// The content first, then the name.
    private static func sync(_ file: URL, _ step: (RepairStep) throws -> Void) throws {
        for item in [file, file.deletingLastPathComponent()] {
            let descriptor = Darwin.open(item.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw StoreError.unavailable(errno) }
            defer { Darwin.close(descriptor) }
            // `fsync` only hands everything to the disk. This empties its memory, if the volume can do it.
            guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw StoreError.unavailable(errno) }
        }
        try step(.synced(file))
    }
}
