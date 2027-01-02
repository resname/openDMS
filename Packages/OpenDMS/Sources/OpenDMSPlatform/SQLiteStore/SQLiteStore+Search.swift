import Foundation
import GRDB
import OpenDMSCore

/// Text, search, and learning from what the user decided.
extension SQLiteStore {
    // MARK: Text and search

    public func saveText(_ pages: [PageText], for id: DocumentID) throws { try write { try Self.saveText(pages, for: id, $0) } }

    static func saveText(_ pages: [PageText], for id: DocumentID, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM document_text WHERE document_id = ?", arguments: [id.rawValue.uuidString])
        for page in pages {
            try insert(into: "document_text", [
                "document_id": id.rawValue.uuidString, "page": page.page, "text": page.text, "source": page.source.rawValue,
            ], db)
        }
        try index(id, db)
    }

    public func saveWithoutText(_ document: Document) throws {
        try write { db in
            try Self.save(document, db)
            try Self.saveText([], for: document.id, db)
        }
    }

    public func documentsWithoutText(after last: DocumentID?, limit: Int) throws -> [Document] {
        try read { db in
            try Self.documents(db, """
                WHERE state IN ('filed', 'review') AND location_kind != 'inbox'
                    AND id NOT IN (SELECT document_id FROM document_text)
                    AND number > ifnull((SELECT number FROM document WHERE id = ?), 0)
                ORDER BY number LIMIT ?
                """, [last?.rawValue.uuidString, limit])
        }
    }

    public func text(of id: DocumentID) throws -> [PageText] {
        try read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM document_text WHERE document_id = ? ORDER BY page",
                arguments: [id.rawValue.uuidString]
            ).map(Self.page)
        }
    }

    static func page(_ row: Row) throws -> PageText {
        PageText(page: try row.value("page"), text: try row.value("text"), source: try row.value("source"))
    }

    public func search(_ query: String, limit: Int) async throws -> [SearchHit] {
        do { return try await find(query, limit) } catch { throw Self.publicError(error) }
    }

    private func find(_ query: String, _ limit: Int) async throws -> [SearchHit] {
        try await searches.read { db in
            let words = try WordFinder(db), parts = try SearchText.parts(of: query, words)
            guard !parts.isEmpty else { return [] }
            // Only words are left, so nothing in the query can be an operator.
            let found = try Row.fetchAll(
                db, sql: """
                    SELECT document.number, document.id FROM (
                        SELECT rowid AS number, rank AS place FROM document_search
                        WHERE document_search MATCH :query AND rank MATCH 'bm25(1.0, 5.0, 5.0, 2.0, 3.0, 1.0)'
                        ORDER BY rank LIMIT :limit
                    ) AS found JOIN document ON document.number = found.number ORDER BY found.place, found.number
                    """,
                arguments: [
                    "query": parts.map { "\"\($0.joined(separator: " "))\"*" }.joined(separator: " AND "),
                    "limit": max(limit, 0),
                ])
            // One after the other, because a text can be long.
            return try found.map { row in
                let columns = try Row.fetchOne(
                    db, sql: "SELECT text, title, sender, type, tags FROM document_search WHERE rowid = ?",
                    arguments: [try row.value("number") as Int64])
                let texts = try ["text", "title", "sender", "type", "tags"].map { try columns?.optional($0) ?? "" }
                return SearchHit(
                    documentID: DocumentID(rawValue: try row.value("id")),
                    excerpt: try SearchText.excerpt(from: texts, parts: parts, words))
            }
        }
    }

    /// Builds the row of a document in the index again.
    static func index(_ id: DocumentID, _ db: Database) throws {
        guard let document = try Row.fetchOne(
            db, sql: "SELECT number, title, sender, type, tags FROM document WHERE id = ?", arguments: [id.rawValue.uuidString])
        else { return }
        // A damaged value must not keep the database from opening.
        func text(_ column: String) -> String { String.fromDatabaseValue(document[column]) ?? "" }
        let number: Int64 = try document.value("number")
        let pages = try String.fetchAll(
            db, sql: "SELECT text FROM document_text WHERE document_id = ? ORDER BY page", arguments: [id.rawValue.uuidString])
        let tags = (try? JSONDecoder().decode([String].self, from: Data(text("tags").utf8))) ?? []
        let columns = [pages.joined(separator: "\n"), text("title"), text("sender"), text("type"), tags.joined(separator: ", ")]
            .map(SearchText.prepared)
        let other = Set(columns.flatMap { SearchText.otherForms(in: $0).map(\.form) }).sorted().joined(separator: "\n")
        try db.execute(sql: "DELETE FROM document_search WHERE rowid = ?", arguments: [number])
        try db.execute(
            sql: "INSERT INTO document_search (rowid, text, title, sender, type, tags, other) VALUES (?, ?, ?, ?, ?, ?, ?)",
            arguments: [number] + StatementArguments(columns + [other]))
    }

    // MARK: Learning

    public func save(_ suggestion: StoredSuggestion) throws {
        try write { db in
            try Self.insert(into: "suggestion", [
                "document_id": suggestion.documentID.rawValue.uuidString, "answer": try suggestion.suggestion.map(JSON.text),
                "model_id": suggestion.modelID, "prompt_version": suggestion.promptVersion, "seconds": suggestion.seconds,
                "created_at": suggestion.createdAt.timeIntervalSinceReferenceDate,
            ], db)
        }
    }

    public func latestSuggestion(for id: DocumentID) throws -> StoredSuggestion? {
        try read { db in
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
        try write { db in
            try Self.insert(into: "decision", [
                "document_id": decision.documentID.rawValue.uuidString, "folder_id": decision.folderID.rawValue.uuidString,
                "metadata": try JSON.text(decision.metadata), "folder_correct": decision.folderCorrect,
                "date_correct": decision.dateCorrect, "sender_correct": decision.senderCorrect,
                "decided_at": decision.decidedAt.timeIntervalSinceReferenceDate, "is_active": decision.isActive,
                "needs_move": decision.needsMove,
                "after_sequence": try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM journal") ?? 0,
            ], db)
        }
    }

    /// The numbers of the decisions that count, see `Decision.isActive`. Found out when reading,
    /// so that nothing that moves a document has to think of it: undo, recovery after a crash, or the
    /// check after a restart.
    ///
    /// The journal says what came after a decision, because the clock of the Mac can change. `move` is
    /// what the user did with a decision: after it and before the next one. A decision also ends when the
    /// move before it is taken back, because it was about what the document was after that move.
    private static let counting = """
        SELECT decision.number FROM document JOIN decision ON decision.number = (
            SELECT max(latest.number) FROM decision AS latest
            WHERE latest.document_id = document.id AND latest.is_active AND NOT EXISTS (
                SELECT 1 FROM journal AS move JOIN journal AS undo
                    ON undo.document_id = move.document_id AND undo.undoes = move.id AND undo.state = 'done'
                WHERE move.document_id = latest.document_id AND move.sequence > latest.after_sequence
                    AND move.state = 'done' AND move.target_folder_id = latest.folder_id
                    AND NOT EXISTS (
                        SELECT 1 FROM decision AS next WHERE next.document_id = latest.document_id
                            AND next.number > latest.number AND next.after_sequence < move.sequence))
                AND NOT EXISTS (
                    SELECT 1 FROM journal AS undo JOIN journal AS undone ON undone.id = undo.undoes
                    WHERE undo.document_id = latest.document_id AND undo.state = 'done'
                        AND undo.sequence > latest.after_sequence AND undone.sequence <= latest.after_sequence))
        WHERE document.state = 'filed' AND document.location_kind = 'folder'
            AND document.location_folder_id = decision.folder_id
            AND NOT EXISTS (
                SELECT 1 FROM journal WHERE journal.document_id = document.id AND (
                    journal.state = 'planned'
                    OR journal.state = 'done' AND journal.cause = 'automatic' AND journal.sequence > decision.after_sequence))
            AND (NOT decision.needs_move OR EXISTS (
                SELECT 1 FROM journal AS move
                WHERE move.document_id = document.id AND move.sequence > decision.after_sequence AND move.state = 'done'
                    AND move.cause = 'user' AND move.undoes IS NULL AND move.target_folder_id = decision.folder_id
                    AND NOT EXISTS (
                        SELECT 1 FROM decision AS next WHERE next.document_id = document.id
                            AND next.number > decision.number AND next.after_sequence < move.sequence)))
        """

    public func decisions() throws -> [Decision] { try decisions("ORDER BY number") }

    public func latestDecision(for id: DocumentID) throws -> Decision? {
        try decisions("WHERE document_id = ? ORDER BY number DESC LIMIT 1", [id.rawValue.uuidString]).first
    }

    private func decisions(_ condition: String, _ arguments: StatementArguments = []) throws -> [Decision] {
        try read { db in
            try Row.fetchAll(
                db, sql: "SELECT *, number IN (\(Self.counting)) AS counts FROM decision \(condition)", arguments: arguments
            ).map { row in
                Decision(
                    documentID: DocumentID(rawValue: try row.value("document_id")),
                    folderID: FolderID(rawValue: try row.value("folder_id")), metadata: try row.json("metadata"),
                    folderCorrect: try row.value("folder_correct"), dateCorrect: try row.value("date_correct"),
                    senderCorrect: try row.value("sender_correct"),
                    decidedAt: Date(timeIntervalSinceReferenceDate: try row.value("decided_at")),
                    needsMove: try row.value("needs_move"), isActive: try row.value("counts"))
            }
        }
    }

    public func confirmedFilings() throws -> [ConfirmedFiling] {
        try read { db in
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
        try read { db in
            // The beginning says what a document is about, and a long one must not take longer.
            var words = Set<String>()
            for word in try WordFinder(db).words(in: SearchText.prepared(String(text.prefix(10_000))))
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
}
