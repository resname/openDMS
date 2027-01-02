import Foundation
import GRDB
import OpenDMSCore

/// The index and the journal in one SQLite database.
public final class SQLiteStore: Store {
    enum Failure: Error, Equatable {
        /// The journal entry does not exist or is closed already.
        case notPlanned
        case unreadable(column: String)
        /// The journal entry has no note for a check.
        case notToCheck
    }

    let database: DatabasePool
    /// Of its own and only for searches, one after the other. However many there are, all others can
    /// read and write meanwhile.
    let searches: DatabaseQueue
    private let clock: @Sendable () -> Date
    private let bootSession: String?

    /// Opens or creates the database.
    ///
    /// - Parameters:
    ///   - url: In a folder that exists. Never in the library, because iCloud can damage a
    ///     database that is in use.
    ///   - clock: For the time at which a journal entry is closed.
    ///   - bootSession: Tells `entriesToCheck` which moves were finished before the Mac was
    ///     restarted. If it is unknown, all of them could be.
    public init(
        url: URL, clock: @escaping @Sendable () -> Date = { Date() }, bootSession: String? = BootSession.current()
    ) throws {
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON")
            // Without this, INSERT OR REPLACE deletes a row and the trigger of the journal stays silent.
            try db.execute(sql: "PRAGMA recursive_triggers = ON")
        }
        self.clock = clock
        self.bootSession = bootSession
        do {
            database = try DatabasePool(path: url.path(percentEncoded: false), configuration: configuration)
            // GRDB chooses NORMAL for WAL when it opens the pool. Then a power failure could undo
            // the entry of a move that happened. Only the one writing connection matters.
            try database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
            try Schema.migrator.migrate(database)
            configuration.readonly = true
            searches = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration)
        } catch {
            throw Self.publicError(error)
        }
    }

    /// Before the file is moved or removed: SQLite would go on with it, or remove the log of the new one.
    /// Everything else fails after that.
    public func close() throws {
        // The other one also if this fails.
        let result = Result { try searches.close() }
        try database.close()
        try result.get()
    }

    // MARK: Access

    func read<Value>(_ work: (Database) throws -> Value) throws -> Value {
        do { return try database.read(work) } catch { throw Self.publicError(error) }
    }

    /// One transaction.
    func write<Value>(_ work: (Database) throws -> Value) throws -> Value {
        do { return try database.write(work) } catch { throw Self.publicError(error) }
    }

    /// The errors of SQLite can contain parts of a document, and nobody outside knows them.
    static func publicError(_ error: any Error) -> any Error {
        if case Failure.unreadable = error { return StoreError.damaged }
        if let error = error as? CocoaError {
            return error.code == .fileWriteOutOfSpace ? StoreError.noSpace : .unavailable(Int32(clamping: error.errorCode))
        }
        guard let error = error as? DatabaseError else { return error }
        return switch error.resultCode {
        case .SQLITE_CORRUPT, .SQLITE_NOTADB: StoreError.damaged
        case .SQLITE_FULL: StoreError.noSpace
        case .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_IOERR, .SQLITE_CANTOPEN, .SQLITE_READONLY, .SQLITE_PERM, .SQLITE_NOMEM,
             .SQLITE_PROTOCOL, .SQLITE_AUTH, .SQLITE_INTERRUPT:
            StoreError.unavailable(error.resultCode.rawValue)
        default: StoreError.refused(error.resultCode.rawValue)
        }
    }

    // MARK: Folders

    public func folders() throws -> [Folder] { try read(Self.folders) }

    public func save(_ folder: Folder) throws { try write { try Self.save(folder, $0) } }

    private static func folders(_ db: Database) throws -> [Folder] {
        try Row.fetchAll(db, sql: "SELECT * FROM folder ORDER BY number").map(folder)
    }

    static func folder(_ row: Row) throws -> Folder {
        Folder(
            id: FolderID(rawValue: try row.value("id")), path: try row.value("path"), fileID: try row.fileID(),
            details: try row.value("details"), subfolderPerYear: try row.value("subfolder_per_year"),
            isActive: try row.value("is_active"), lostPath: try row.optional("lost_path"))
    }

    private static func save(_ folder: Folder, _ db: Database) throws {
        try upsert(into: "folder", [
            "id": folder.id.rawValue.uuidString, "path": folder.path.precomposedStringWithCanonicalMapping,
            "file_id": folder.fileID.map(Int64.init(bitPattern:)), "details": folder.details,
            "subfolder_per_year": folder.subfolderPerYear, "is_active": folder.isActive,
            "lost_path": folder.lostPath?.precomposedStringWithCanonicalMapping,
        ], db)
    }

    // MARK: Documents

    public func document(_ id: DocumentID) throws -> Document? {
        try documents("WHERE id = ?", [id.rawValue.uuidString]).first
    }

    public func save(_ document: Document) throws { try write { try Self.save(document, $0) } }

    public func document(fileID: UInt64) throws -> Document? {
        try documents(
            "WHERE file_id = ? ORDER BY state = 'missing', number DESC LIMIT 1", [Int64(bitPattern: fileID)]).first
    }

    public func documents(sha256: String) throws -> [Document] {
        try documents("WHERE sha256 = ? ORDER BY number", [sha256])
    }

    public func documents(in states: Set<DocumentState>) throws -> [Document] {
        try documents("WHERE state IN (SELECT value FROM json_each(?)) ORDER BY number", [JSON.text(states)])
    }

    private func documents(_ condition: String, _ arguments: StatementArguments) throws -> [Document] {
        try read { try Self.documents($0, condition, arguments) }
    }

    static func documents(
        _ db: Database, _ condition: String, _ arguments: StatementArguments = []
    ) throws -> [Document] {
        try Row.fetchAll(db, sql: "SELECT * FROM document \(condition)", arguments: arguments).map { row in
            Document(
                id: DocumentID(rawValue: try row.value("id")), state: try row.value("state"),
                location: try row.location("location"), originalName: try row.value("original_name"),
                fileID: try row.fileID() ?? 0, size: try row.value("size"), sha256: try row.optional("sha256"),
                modified: try row.optional("modified_at").map(Date.init(timeIntervalSinceReferenceDate:)),
                reasons: try row.json("reasons"), metadata: try row.metadata(),
                folderID: try row.optional("chosen_folder_id").map(FolderID.init(rawValue:)),
                receivedAt: Date(timeIntervalSinceReferenceDate: try row.value("received_at")),
                filedAt: try row.optional("filed_at").map(Date.init(timeIntervalSinceReferenceDate:)),
                fileChosenAfter: try row.optional("file_chosen_after"))
        }
    }

    static func save(_ document: Document, _ db: Database) throws {
        let metadata = document.metadata
        var values: [String: (any DatabaseValueConvertible)?] = [
            "id": document.id.rawValue.uuidString, "state": document.state.rawValue,
            "original_name": document.originalName.precomposedStringWithCanonicalMapping,
            "file_id": Int64(bitPattern: document.fileID), "size": document.size, "sha256": document.sha256,
            "modified_at": document.modified?.timeIntervalSinceReferenceDate, "reasons": try JSON.text(document.reasons), "type": metadata?.documentType, "sender": metadata?.sender,
            "date": metadata?.date?.iso, "reference_year": metadata?.referenceYear, "title": metadata?.title,
            "tags": try metadata.map { try JSON.text($0.tags) }, "chosen_folder_id": document.folderID?.rawValue.uuidString,
            "received_at": document.receivedAt.timeIntervalSinceReferenceDate,
            "filed_at": document.filedAt?.timeIntervalSinceReferenceDate, "file_chosen_after": document.fileChosenAfter,
        ]
        values.merge(columns(for: document.location, "location")) { $1 }
        // Indexing a long text again takes time, and most changes are about the place.
        let indexed = values.filter { ["id", "type", "sender", "title", "tags"].contains($0.key) }
        let isUnchanged = try Row.fetchOne(
            db, sql: "SELECT 1 FROM document WHERE \(indexed.keys.map { "\($0) IS :\($0)" }.joined(separator: " AND "))",
            arguments: StatementArguments(indexed)) != nil
        try upsert(into: "document", values, db)
        if document.state != .pending {
            try db.execute(sql: "DELETE FROM attempt WHERE document_id = ?", arguments: [document.id.rawValue.uuidString])
        }
        if !isUnchanged { try index(document.id, db) }
    }

    // MARK: Journal

    public func append(_ entry: JournalEntry) throws -> JournalEntry {
        try write { db in
            var values: [String: (any DatabaseValueConvertible)?] = [
                "id": entry.id.rawValue.uuidString, "kind": entry.kind.rawValue, "cause": entry.trigger.rawValue,
                "document_id": entry.documentID?.rawValue.uuidString, "folder_id": entry.folderID?.rawValue.uuidString,
                "file_id": Int64(bitPattern: entry.fileID), "size": entry.size, "sha256": entry.sha256,
                "undoes": entry.undoes?.rawValue.uuidString, "state": entry.state.rawValue,
                "previous_metadata": try entry.previousMetadata.map(JSON.text),
                "created_at": entry.createdAt.timeIntervalSinceReferenceDate,
                "finished_at": entry.finishedAt?.timeIntervalSinceReferenceDate,
            ]
            values.merge(Self.columns(for: entry.source, "source")) { $1 }
            values.merge(Self.columns(for: entry.target, "target")) { $1 }
            try Self.insert(into: "journal", values, db)
            var appended = entry
            appended.sequence = db.lastInsertedRowID
            return appended
        }
    }

    public func retarget(_ id: JournalID, to target: Location) throws {
        try write { try Self.change(id, Self.columns(for: target, "target"), $0) }
    }

    public func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws {
        try write { db in
            try Self.change(
                id, ["state": state.rawValue, "finished_at": clock().timeIntervalSinceReferenceDate], db)
            if state == .done {
                try Self.insert(
                    into: "finished_move", ["entry_id": id.rawValue.uuidString, "boot_session": bootSession], db)
            }
            try Self.save(document, folder.map { [$0] } ?? [], db)
        }
    }

    public func entriesToCheck() throws -> [JournalEntry] {
        try entries(
            """
            WHERE id IN (SELECT entry_id FROM finished_move WHERE :current IS NULL OR boot_session IS NOT :current)
            ORDER BY sequence DESC
            """, ["current": bootSession])
    }

    public func finishCheck(
        of entries: [JournalID], notMoved: [JournalID], document: Document?, folders: [Folder]
    ) throws {
        try write { db in
            for id in notMoved {
                try db.execute(
                    sql: """
                        UPDATE journal SET state = 'notMoved'
                        WHERE id = ? AND state = 'done' AND id IN (SELECT entry_id FROM finished_move)
                        """, arguments: [id.rawValue.uuidString])
                guard db.changesCount == 1 else { throw Failure.notToCheck }
                // What the user said after this move was about the document as it was then.
                try db.execute(
                    sql: """
                        UPDATE decision SET is_active = 0 WHERE EXISTS (
                            SELECT 1 FROM journal WHERE journal.id = ? AND journal.document_id = decision.document_id
                                AND journal.sequence <= decision.after_sequence)
                        """, arguments: [id.rawValue.uuidString])
            }
            for id in entries {
                try db.execute(sql: "DELETE FROM finished_move WHERE entry_id = ?", arguments: [id.rawValue.uuidString])
                guard db.changesCount == 1 else { throw Failure.notToCheck }
            }
            try Self.save(document, folders, db)
        }
    }

    private static func save(_ document: Document?, _ folders: [Folder], _ db: Database) throws {
        if let document {
            let known = try documents(db, "WHERE id = ?", [document.id.rawValue.uuidString]).first?.sha256
            try save(document, db)
            // The user has edited it before the move, and nobody has read it since.
            if let known, known != document.sha256 { try saveText([], for: document.id, db) }
        }
        guard !folders.isEmpty else { return }
        // All of them start from the old paths. One after the other, a folder could take along
        // what is in another one that had its new path.
        let old = try Self.folders(db), changes = folders.compactMap { FolderPathChange(of: $0, in: old) }
        for folder in changes.flatMap(\.movedFolders) where !folders.contains(where: { $0.id == folder.id }) {
            try save(folder, db)
        }
        for folder in folders { try save(folder, db) }
        guard !changes.isEmpty else { return }
        for var document in try documents(db, "WHERE location_kind != 'inbox'") {
            guard let location = changes.lazy.compactMap({ $0.location(replacing: document.location) }).first
            else { continue }
            document.location = location
            try save(document, db)
        }
    }

    public func plannedEntries() throws -> [JournalEntry] { try entries("WHERE state = 'planned' ORDER BY sequence") }

    public func journal(for document: DocumentID) throws -> [JournalEntry] {
        try entries("WHERE document_id = ? ORDER BY sequence DESC", [document.rawValue.uuidString])
    }

    public func journal(before sequence: Int64?, limit: Int) throws -> [JournalEntry] {
        try entries("WHERE sequence < ? ORDER BY sequence DESC LIMIT ?", [sequence ?? .max, limit])
    }

    func entries(_ condition: String, _ arguments: StatementArguments = []) throws -> [JournalEntry] {
        try read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM journal \(condition)", arguments: arguments).map { row in
                JournalEntry(
                    id: JournalID(rawValue: try row.value("id")), sequence: try row.value("sequence"),
                    kind: try row.value("kind"), trigger: try row.value("cause"),
                    documentID: try row.optional("document_id").map(DocumentID.init(rawValue:)),
                    folderID: try row.optional("folder_id").map(FolderID.init(rawValue:)),
                    source: try row.location("source"), target: try row.location("target"),
                    fileID: try row.fileID() ?? 0, size: try row.value("size"), sha256: try row.optional("sha256"),
                    undoes: try row.optional("undoes").map(JournalID.init(rawValue:)),
                    previousMetadata: try row.optionalJSON("previous_metadata"), state: try row.value("state"),
                    createdAt: Date(timeIntervalSinceReferenceDate: try row.value("created_at")),
                    finishedAt: try row.optional("finished_at").map(Date.init(timeIntervalSinceReferenceDate:)))
            }
        }
    }

    /// Changes a planned entry, and nothing that is closed.
    private static func change(_ id: JournalID, _ values: [String: (any DatabaseValueConvertible)?], _ db: Database) throws {
        let assignments = values.keys.map { "\($0) = :\($0)" }.joined(separator: ", ")
        try db.execute(
            sql: "UPDATE journal SET \(assignments) WHERE id = :id AND state = 'planned'",
            arguments: StatementArguments(values.merging(["id": id.rawValue.uuidString]) { $1 }))
        guard db.changesCount == 1 else { throw Failure.notPlanned }
    }

    // MARK: Writing

    private static func columns(for location: Location, _ prefix: String) -> [String: (any DatabaseValueConvertible)?] {
        let (kind, folder, path): (String, FolderID?, String) = switch location {
        case .inbox(let name): ("inbox", nil, name)
        case .folder(let id, let path): ("folder", id, path)
        case .library(let path): ("library", nil, path)
        }
        return [
            "\(prefix)_kind": kind, "\(prefix)_folder_id": folder?.rawValue.uuidString,
            "\(prefix)_path": path.precomposedStringWithCanonicalMapping,
        ]
    }

    static func insert(
        into table: String, _ values: [String: (any DatabaseValueConvertible)?], _ db: Database, orElse conflict: String = ""
    ) throws {
        let names = values.keys.joined(separator: ", "), places = values.keys.map { ":" + $0 }.joined(separator: ", ")
        try db.execute(
            sql: "INSERT INTO \(table) (\(names)) VALUES (\(places)) \(conflict)", arguments: StatementArguments(values))
    }

    /// Updates in place. `INSERT OR REPLACE` would delete the row and lose its number.
    private static func upsert(
        into table: String, _ values: [String: (any DatabaseValueConvertible)?], _ db: Database
    ) throws {
        let assignments = values.keys.filter { $0 != "id" }.map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        try insert(into: table, values, db, orElse: "ON CONFLICT (id) DO UPDATE SET \(assignments)")
    }
}

enum JSON {
    static func text(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
}

/// Reading a damaged row throws. The accessors of GRDB would end the app instead.
extension Row {
    func optional<Value: DatabaseValueConvertible>(_ column: String) throws -> Value? {
        guard let value: DatabaseValue = self[column], !value.isNull else { return nil }
        guard let result = Value.fromDatabaseValue(value) else { throw SQLiteStore.Failure.unreadable(column: column) }
        return result
    }

    func value<Value: DatabaseValueConvertible>(_ column: String) throws -> Value {
        guard let value: Value = try optional(column) else { throw SQLiteStore.Failure.unreadable(column: column) }
        return value
    }

    func value<Value: RawRepresentable<String>>(_ column: String) throws -> Value {
        guard let value = Value(rawValue: try value(column)) else { throw SQLiteStore.Failure.unreadable(column: column) }
        return value
    }

    func value(_ column: String) throws -> UUID {
        guard let id = UUID(uuidString: try value(column)) else { throw SQLiteStore.Failure.unreadable(column: column) }
        return id
    }

    func optional(_ column: String) throws -> UUID? {
        let text: String? = try optional(column)
        return try text == nil ? nil : value(column)
    }

    func json<Value: Decodable>(_ column: String) throws -> Value {
        // The error of the decoder can contain parts of the text.
        guard let value = try? JSONDecoder().decode(Value.self, from: Data((try value(column) as String).utf8))
        else { throw SQLiteStore.Failure.unreadable(column: column) }
        return value
    }

    func optionalJSON<Value: Decodable>(_ column: String) throws -> Value? {
        let text: String? = try optional(column)
        return try text == nil ? nil : json(column)
    }

    func fileID() throws -> UInt64? { (try optional("file_id") as Int64?).map(UInt64.init(bitPattern:)) }

    func location(_ prefix: String) throws -> Location {
        let path: String = try value("\(prefix)_path")
        switch try value("\(prefix)_kind") as String {
        case "inbox": return .inbox(name: path)
        case "folder": return .folder(FolderID(rawValue: try value("\(prefix)_folder_id")), path: path)
        case "library": return .library(path: path)
        default: throw SQLiteStore.Failure.unreadable(column: "\(prefix)_kind")
        }
    }

    func metadata() throws -> DocumentMetadata? {
        guard let title: String = try optional("title") else { return nil }
        let date = try (optional("date") as String?).map { text in
            guard let date = CalendarDate(iso: text) else { throw SQLiteStore.Failure.unreadable(column: "date") }
            return date
        }
        return DocumentMetadata(
            documentType: try value("type"), sender: try optional("sender"), date: date,
            referenceYear: try optional("reference_year"), title: title, tags: try json("tags"))
    }
}
