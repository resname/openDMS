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
        database = try DatabasePool(path: url.path(percentEncoded: false), configuration: configuration)
        self.clock = clock
        self.bootSession = bootSession
        // GRDB chooses NORMAL for WAL when it opens the pool. Then a power failure could undo
        // the entry of a move that happened. Only the one writing connection matters.
        try database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
        try Schema.migrator.migrate(database)
    }

    // MARK: Folders

    public func folders() throws -> [Folder] { try database.read(Self.folders) }

    public func save(_ folder: Folder) throws { try database.write { try Self.save(folder, $0) } }

    private static func folders(_ db: Database) throws -> [Folder] {
        try Row.fetchAll(db, sql: "SELECT * FROM folder ORDER BY number").map { row in
            Folder(
                id: FolderID(rawValue: try row.value("id")), path: try row.value("path"), fileID: try row.fileID(),
                details: try row.value("details"), subfolderPerYear: try row.value("subfolder_per_year"),
                isActive: try row.value("is_active"))
        }
    }

    private static func save(_ folder: Folder, _ db: Database) throws {
        try upsert(into: "folder", [
            "id": folder.id.rawValue.uuidString, "path": folder.path.precomposedStringWithCanonicalMapping,
            "file_id": folder.fileID.map(Int64.init(bitPattern:)), "details": folder.details,
            "subfolder_per_year": folder.subfolderPerYear, "is_active": folder.isActive,
        ], db)
    }

    // MARK: Documents

    public func document(_ id: DocumentID) throws -> Document? {
        try documents("WHERE id = ?", [id.rawValue.uuidString]).first
    }

    public func save(_ document: Document) throws { try database.write { try Self.save(document, $0) } }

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
        try database.read { try Self.documents($0, condition, arguments) }
    }

    private static func documents(
        _ db: Database, _ condition: String, _ arguments: StatementArguments = []
    ) throws -> [Document] {
        try Row.fetchAll(db, sql: "SELECT * FROM document \(condition)", arguments: arguments).map { row in
            Document(
                id: DocumentID(rawValue: try row.value("id")), state: try row.value("state"),
                location: try row.location("location"), originalName: try row.value("original_name"),
                fileID: try row.fileID() ?? 0, size: try row.value("size"), sha256: try row.optional("sha256"),
                reasons: try row.json("reasons"), metadata: try row.metadata(),
                folderID: try row.optional("chosen_folder_id").map(FolderID.init(rawValue:)),
                receivedAt: Date(timeIntervalSinceReferenceDate: try row.value("received_at")),
                filedAt: try row.optional("filed_at").map(Date.init(timeIntervalSinceReferenceDate:)))
        }
    }

    private static func save(_ document: Document, _ db: Database) throws {
        let metadata = document.metadata
        var values: [String: (any DatabaseValueConvertible)?] = [
            "id": document.id.rawValue.uuidString, "state": document.state.rawValue,
            "original_name": document.originalName.precomposedStringWithCanonicalMapping,
            "file_id": Int64(bitPattern: document.fileID), "size": document.size, "sha256": document.sha256,
            "reasons": try JSON.text(document.reasons), "type": metadata?.documentType, "sender": metadata?.sender,
            "date": metadata?.date?.iso, "reference_year": metadata?.referenceYear, "title": metadata?.title,
            "tags": try metadata.map { try JSON.text($0.tags) }, "chosen_folder_id": document.folderID?.rawValue.uuidString,
            "received_at": document.receivedAt.timeIntervalSinceReferenceDate,
            "filed_at": document.filedAt?.timeIntervalSinceReferenceDate,
        ]
        values.merge(columns(for: document.location, "location")) { $1 }
        // Indexing a long text again takes time, and most changes are about the place.
        let indexed = values.filter { ["id", "type", "sender", "title", "tags"].contains($0.key) }
        let isUnchanged = try Row.fetchOne(
            db, sql: "SELECT 1 FROM document WHERE \(indexed.keys.map { "\($0) IS :\($0)" }.joined(separator: " AND "))",
            arguments: StatementArguments(indexed)) != nil
        try upsert(into: "document", values, db)
        if !isUnchanged { try index(document.id, db) }
    }

    // MARK: Text and search

    public func saveText(_ pages: [PageText], for id: DocumentID) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM document_text WHERE document_id = ?", arguments: [id.rawValue.uuidString])
            for page in pages {
                try Self.insert(into: "document_text", [
                    "document_id": id.rawValue.uuidString, "page": page.page, "text": page.text,
                    "source": page.source.rawValue,
                ], db)
            }
            try Self.index(id, db)
        }
    }

    public func text(of id: DocumentID) throws -> [PageText] {
        try database.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM document_text WHERE document_id = ? ORDER BY page",
                arguments: [id.rawValue.uuidString]
            ).map { PageText(page: try $0.value("page"), text: try $0.value("text"), source: try $0.value("source")) }
        }
    }

    public func search(_ query: String, limit: Int) throws -> [SearchHit] {
        try database.read { db in
            // Each part becomes words exactly as in the index, so nothing in it can be an operator.
            // `T-Mobile` stays together, and only its last word can be longer.
            let parts = try query.split(whereSeparator: \.isWhitespace)
                .map { try Self.words(in: String($0), db).joined(separator: " ") }.filter { !$0.isEmpty }
            guard !parts.isEmpty else { return [] }
            return try Row.fetchAll(
                db, sql: """
                    SELECT document.id, found.excerpt FROM (
                        SELECT rowid AS number, rank AS place,
                            snippet(document_search, -1, :start, :end, '…', 16) AS excerpt
                        FROM document_search
                        WHERE document_search MATCH :query AND rank MATCH 'bm25(1.0, 5.0, 5.0, 2.0, 3.0)'
                        ORDER BY rank LIMIT :limit
                    ) AS found JOIN document ON document.number = found.number ORDER BY found.place, found.number
                    """,
                arguments: [
                    "start": String(Mark.start), "end": String(Mark.end),
                    "query": parts.map { "\"\($0)\"*" }.joined(separator: " AND "), "limit": max(limit, 0),
                ]
            ).map { row in
                SearchHit(documentID: DocumentID(rawValue: try row.value("id")), excerpt: Self.excerpt(try row.value("excerpt")))
            }
        }
    }

    /// Characters that no text can contain, because Unicode reserves them for uses like this.
    private enum Mark {
        static let start = Unicode.Scalar(0xFDD0 as UInt32)!, end = Unicode.Scalar(0xFDD1 as UInt32)!
    }

    private static func excerpt(_ marked: String) -> AttributedString {
        let scalars = Schema.original(marked.split(whereSeparator: \.isWhitespace).joined(separator: " ")).unicodeScalars
        var excerpt = AttributedString(), isFound = false
        for part in scalars.split(
            omittingEmptySubsequences: false, whereSeparator: { $0 == Mark.start || $0 == Mark.end }
        ) {
            var run = AttributedString(String(part))
            if isFound { run.inlinePresentationIntent = .stronglyEmphasized }
            excerpt += run
            isFound.toggle()
        }
        return excerpt
    }

    private static func index(_ id: DocumentID, _ db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM document_search WHERE rowid = (SELECT number FROM document WHERE id = :id);
                INSERT INTO document_search (rowid, text, title, sender, type, tags)
                SELECT number, text, title, sender, type, tags FROM document_content WHERE id = :id;
                """, arguments: ["id": id.rawValue.uuidString])
    }

    /// As in the index: in lower case, without diacritics, and with `ss` for `ß`.
    private static func words(in text: String, _ db: Database) throws -> [String] {
        try db.makeTokenizer(.unicode61(diacritics: .remove))
            .tokenize(document: text.replacing("ß", with: "ss").replacing("ẞ", with: "ss")).map(\.token)
    }

    // MARK: Learning

    public func save(_ suggestion: StoredSuggestion) throws {
        try database.write { db in
            try Self.insert(into: "suggestion", [
                "document_id": suggestion.documentID.rawValue.uuidString, "answer": try suggestion.suggestion.map(JSON.text),
                "model_id": suggestion.modelID, "prompt_version": suggestion.promptVersion, "seconds": suggestion.seconds,
                "created_at": suggestion.createdAt.timeIntervalSinceReferenceDate,
            ], db)
        }
    }

    public func latestSuggestion(for id: DocumentID) throws -> StoredSuggestion? {
        try database.read { db in
            try Row.fetchOne(
                db, sql: "SELECT * FROM suggestion WHERE document_id = ? ORDER BY number DESC LIMIT 1",
                arguments: [id.rawValue.uuidString]
            ).map { row in
                StoredSuggestion(
                    documentID: id, suggestion: try (row.optional("answer") as String?).map { _ in try row.json("answer") },
                    modelID: try row.value("model_id"), promptVersion: try row.value("prompt_version"),
                    seconds: try row.value("seconds"),
                    createdAt: Date(timeIntervalSinceReferenceDate: try row.value("created_at")))
            }
        }
    }

    public func save(_ decision: Decision) throws {
        try database.write { db in
            try Self.insert(into: "decision", [
                "document_id": decision.documentID.rawValue.uuidString, "folder_id": decision.folderID.rawValue.uuidString,
                "metadata": try JSON.text(decision.metadata), "folder_correct": decision.folderCorrect,
                "date_correct": decision.dateCorrect, "sender_correct": decision.senderCorrect,
                "decided_at": decision.decidedAt.timeIntervalSinceReferenceDate, "is_active": decision.isActive,
                "after_sequence": try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM journal") ?? 0,
            ], db)
        }
    }

    /// The numbers of the decisions that count, see `Decision.isActive`. Found out when reading,
    /// so that nothing that moves a document has to think of it: undo, recovery after a crash, or the
    /// check after a restart.
    ///
    /// The journal says what came after a decision, because the clock of the Mac can change. `move` is
    /// what the user did with a decision: after it and before the next one.
    private static let counting = """
        SELECT decision.number FROM document JOIN decision ON decision.number = (
            SELECT max(latest.number) FROM decision AS latest
            WHERE latest.document_id = document.id AND latest.is_active AND NOT EXISTS (
                SELECT 1 FROM journal AS move JOIN journal AS undo
                    ON undo.document_id = move.document_id AND undo.undoes = move.id AND undo.state = 'done'
                WHERE move.document_id = latest.document_id AND move.sequence > latest.after_sequence
                    AND move.state = 'done' AND move.cause = 'user' AND move.target_folder_id = latest.folder_id
                    AND NOT EXISTS (
                        SELECT 1 FROM decision AS next WHERE next.document_id = latest.document_id
                            AND next.number > latest.number AND next.after_sequence < move.sequence)))
        WHERE document.state = 'filed' AND document.location_kind = 'folder'
            AND document.location_folder_id = decision.folder_id
            AND NOT EXISTS (
                SELECT 1 FROM journal WHERE journal.document_id = document.id AND (
                    journal.state = 'planned'
                    OR journal.state = 'done' AND journal.cause = 'automatic' AND journal.sequence > decision.after_sequence))
        """

    public func decisions() throws -> [Decision] {
        try database.read { db in
            try Row.fetchAll(
                db, sql: "SELECT *, number IN (\(Self.counting)) AS counts FROM decision ORDER BY number"
            ).map { row in
                Decision(
                    documentID: DocumentID(rawValue: try row.value("document_id")),
                    folderID: FolderID(rawValue: try row.value("folder_id")), metadata: try row.json("metadata"),
                    folderCorrect: try row.value("folder_correct"), dateCorrect: try row.value("date_correct"),
                    senderCorrect: try row.value("sender_correct"),
                    decidedAt: Date(timeIntervalSinceReferenceDate: try row.value("decided_at")),
                    isActive: try row.value("counts"))
            }
        }
    }

    public func confirmedFilings() throws -> [ConfirmedFiling] {
        try database.read { db in
            try Row.fetchAll(
                db, sql: """
                    SELECT document_id, folder_id, metadata ->> '$.sender' AS sender,
                        metadata ->> '$.documentType' AS type, metadata ->> '$.title' AS title
                    FROM decision JOIN folder ON folder.id = decision.folder_id AND folder.is_active
                    WHERE decision.number IN (\(Self.counting)) ORDER BY decision.number DESC
                    """
            ).map { row in
                ConfirmedFiling(
                    documentID: DocumentID(rawValue: try row.value("document_id")),
                    folderID: FolderID(rawValue: try row.value("folder_id")), sender: try row.optional("sender"),
                    documentType: try row.value("type"), title: try row.value("title"))
            }
        }
    }

    public func similarFiled(to text: String, limit: Int) throws -> [DocumentID] {
        try database.read { db in
            // The beginning says what a document is about, and a long one must not take longer.
            var words = Set<String>()
            for word in try Self.words(in: String(text.prefix(10_000)), db)
            where word.count > 2 && words.count < 400 { words.insert(word) }
            // A word from every tenth document says little and takes most of the time.
            let unusual = try String.fetchAll(
                db, sql: """
                    SELECT term FROM document_word WHERE term IN (SELECT value FROM json_each(:words))
                        AND doc <= max(20, (SELECT count(*) FROM document) / 10)
                    """, arguments: ["words": JSON.text(words.sorted())])
            guard !unusual.isEmpty else { return [] }
            return try Row.fetchAll(
                db, sql: """
                    SELECT document.id FROM document_search JOIN document ON document.number = document_search.rowid
                    WHERE document_search MATCH :query AND document.id IN (
                        SELECT document_id FROM decision JOIN folder ON folder.id = decision.folder_id AND folder.is_active
                        WHERE decision.number IN (\(Self.counting)))
                    ORDER BY bm25(document_search), document.number DESC LIMIT :limit
                    """,
                arguments: [
                    "query": "text : (\(unusual.map { "\"\($0)\"" }.joined(separator: " OR ")))", "limit": max(limit, 0),
                ]
            ).map { DocumentID(rawValue: try $0.value("id")) }
        }
    }

    // MARK: Journal

    public func append(_ entry: JournalEntry) throws -> JournalEntry {
        try database.write { db in
            var values: [String: (any DatabaseValueConvertible)?] = [
                "id": entry.id.rawValue.uuidString, "kind": entry.kind.rawValue, "cause": entry.trigger.rawValue,
                "document_id": entry.documentID?.rawValue.uuidString, "folder_id": entry.folderID?.rawValue.uuidString,
                "file_id": Int64(bitPattern: entry.fileID), "size": entry.size, "sha256": entry.sha256,
                "undoes": entry.undoes?.rawValue.uuidString, "state": entry.state.rawValue,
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
        try database.write { try Self.change(id, Self.columns(for: target, "target"), $0) }
    }

    public func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws {
        try database.write { db in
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
        try database.write { db in
            for id in notMoved {
                try db.execute(
                    sql: """
                        UPDATE journal SET state = 'notMoved'
                        WHERE id = ? AND state = 'done' AND id IN (SELECT entry_id FROM finished_move)
                        """, arguments: [id.rawValue.uuidString])
                guard db.changesCount == 1 else { throw Failure.notToCheck }
            }
            for id in entries {
                try db.execute(sql: "DELETE FROM finished_move WHERE entry_id = ?", arguments: [id.rawValue.uuidString])
                guard db.changesCount == 1 else { throw Failure.notToCheck }
            }
            try Self.save(document, folders, db)
        }
    }

    private static func save(_ document: Document?, _ folders: [Folder], _ db: Database) throws {
        if let document { try save(document, db) }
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

    private func entries(_ condition: String, _ arguments: StatementArguments = []) throws -> [JournalEntry] {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM journal \(condition)", arguments: arguments).map { row in
                JournalEntry(
                    id: JournalID(rawValue: try row.value("id")), sequence: try row.value("sequence"),
                    kind: try row.value("kind"), trigger: try row.value("cause"),
                    documentID: try row.optional("document_id").map(DocumentID.init(rawValue:)),
                    folderID: try row.optional("folder_id").map(FolderID.init(rawValue:)),
                    source: try row.location("source"), target: try row.location("target"),
                    fileID: try row.fileID() ?? 0, size: try row.value("size"), sha256: try row.optional("sha256"),
                    undoes: try row.optional("undoes").map(JournalID.init(rawValue:)), state: try row.value("state"),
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

    private static func insert(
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

private enum JSON {
    static func text(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
}

/// Reading a damaged row throws. The accessors of GRDB would end the app instead.
private extension Row {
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
