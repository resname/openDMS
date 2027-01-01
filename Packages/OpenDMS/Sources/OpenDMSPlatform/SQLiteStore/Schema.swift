import Foundation
import GRDB
import OpenDMSCore

/// The tables of the index. A released migration never changes, a new version adds one.
enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { try $0.execute(sql: v1) }
        migrator.registerMigration("v2") { try $0.execute(sql: v2) }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: v3)
            for id in try String.fetchAll(db, sql: "SELECT id FROM document").compactMap(UUID.init(uuidString:)) {
                try SQLiteStore.index(DocumentID(rawValue: id), db)
            }
        }
        // Depends only on v1, so it can come before or after any other.
        migrator.registerMigration("folder-lost-path") { try $0.execute(sql: "ALTER TABLE folder ADD COLUMN lost_path TEXT") }
        migrator.registerMigration("engine") { try $0.execute(sql: engine) }
        migrator.registerMigration("opening") { try $0.execute(sql: opening) }
        migrator.registerMigration("replacement") { try $0.execute(sql: replacement) }
        migrator.registerMigration("document-modified") { try $0.execute(sql: "ALTER TABLE document ADD COLUMN modified_at REAL") }
        // Depends only on v1. Nothing in the app saved a decision before.
        migrator.registerMigration("decision-needs-move") {
            try $0.execute(sql: "ALTER TABLE decision ADD COLUMN needs_move INTEGER NOT NULL DEFAULT 0")
        }
        // JSON. Depends only on v1.
        migrator.registerMigration("journal-previous-metadata") {
            try $0.execute(sql: "ALTER TABLE journal ADD COLUMN previous_metadata TEXT")
        }
        // A sequence of the journal. Depends only on v1.
        migrator.registerMigration("document-file-chosen") {
            try $0.execute(sql: "ALTER TABLE document ADD COLUMN file_chosen_after INTEGER")
        }
        return migrator
    }

    /// IDs are UUIDs as text, points in time are seconds since 2001 as in `Date`, and file
    /// IDs are stored as signed numbers with the same bits. A location takes three columns,
    /// and its path is composed Unicode.
    ///
    /// Row numbers are explicit, because `VACUUM` could change others: `document_search`
    /// refers to `document.number`, and `journal.sequence` must never be used twice.
    private static let v1 = """
        CREATE TABLE folder (
            number INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            path TEXT NOT NULL,
            file_id INTEGER,
            details TEXT NOT NULL,
            subfolder_per_year INTEGER NOT NULL,
            is_active INTEGER NOT NULL
        );

        CREATE TABLE document (
            number INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            state TEXT NOT NULL,
            location_kind TEXT NOT NULL,
            location_folder_id TEXT REFERENCES folder (id),
            location_path TEXT NOT NULL,
            original_name TEXT NOT NULL,
            file_id INTEGER NOT NULL,
            size INTEGER NOT NULL,
            sha256 TEXT,
            reasons TEXT NOT NULL,          -- JSON
            type TEXT,                      -- type, title and tags are set together
            sender TEXT,
            date TEXT,                      -- YYYY-MM-DD
            reference_year INTEGER,
            title TEXT,
            tags TEXT,                      -- JSON
            chosen_folder_id TEXT REFERENCES folder (id),
            received_at REAL NOT NULL,
            filed_at REAL
        );
        CREATE INDEX document_file_id ON document (file_id);
        CREATE INDEX document_sha256 ON document (sha256);
        CREATE INDEX document_state ON document (state);

        CREATE TABLE document_text (
            document_id TEXT NOT NULL REFERENCES document (id),
            page INTEGER NOT NULL,
            text TEXT NOT NULL,
            source TEXT NOT NULL,
            PRIMARY KEY (document_id, page)
        );
        -- One row per document, with the row number of the document.
        CREATE VIRTUAL TABLE document_search USING fts5 (
            text, title, sender, type, tags, tokenize = 'unicode61 remove_diacritics 2'
        );

        CREATE TABLE suggestion (
            number INTEGER PRIMARY KEY,
            document_id TEXT NOT NULL REFERENCES document (id),
            answer TEXT,                    -- JSON, nothing if the model gave no usable answer
            model_id TEXT NOT NULL,
            prompt_version TEXT NOT NULL,
            seconds REAL NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX suggestion_document_id ON suggestion (document_id);

        CREATE TABLE decision (
            number INTEGER PRIMARY KEY,
            document_id TEXT NOT NULL REFERENCES document (id),
            folder_id TEXT NOT NULL REFERENCES folder (id),
            metadata TEXT NOT NULL,         -- JSON
            folder_correct INTEGER NOT NULL,
            date_correct INTEGER NOT NULL,
            sender_correct INTEGER NOT NULL,
            decided_at REAL NOT NULL,
            is_active INTEGER NOT NULL
        );
        CREATE INDEX decision_document_id ON decision (document_id);

        CREATE TABLE journal (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL,
            cause TEXT NOT NULL,            -- user or automatic
            document_id TEXT REFERENCES document (id),
            folder_id TEXT REFERENCES folder (id),
            source_kind TEXT NOT NULL,
            source_folder_id TEXT,
            source_path TEXT NOT NULL,
            target_kind TEXT NOT NULL,
            target_folder_id TEXT,
            target_path TEXT NOT NULL,
            file_id INTEGER NOT NULL,
            size INTEGER NOT NULL,
            sha256 TEXT,
            undoes TEXT REFERENCES journal (id),
            state TEXT NOT NULL,
            created_at REAL NOT NULL,
            finished_at REAL
        );
        CREATE INDEX journal_document_id ON journal (document_id);
        CREATE INDEX journal_planned ON journal (state) WHERE state = 'planned';
        CREATE TRIGGER journal_is_never_deleted BEFORE DELETE ON journal
        BEGIN
            SELECT RAISE(ABORT, 'Journal entries are never deleted');
        END;
        """

    /// A row disappears when its move was checked.
    private static let v2 = """
        CREATE TABLE finished_move (
            entry_id TEXT PRIMARY KEY REFERENCES journal (id),
            boot_session TEXT               -- in which it was finished, nothing if unknown
        );
        """

    /// Nothing used the search index and the table of decisions before. The index gets filled, with
    /// indexes for prefixes, because every search looks for them. `other` has other ways to write what
    /// is in the document, see `SearchText.otherForms`.
    private static let v3 = """
        -- The newest journal entry when it was saved. Nothing saved a decision before this version.
        ALTER TABLE decision ADD COLUMN after_sequence INTEGER NOT NULL DEFAULT 0;

        DROP TABLE document_search;
        CREATE VIRTUAL TABLE document_search USING fts5 (
            text, title, sender, type, tags, other, tokenize = 'unicode61 remove_diacritics 2', prefix = '1 2 3'
        );
        -- In how many documents a word occurs.
        CREATE VIRTUAL TABLE document_word USING fts5vocab (document_search, row);
        """

    /// What has to survive the end of the app while documents are processed. Depends only on v1.
    private static let engine = """
        -- How often the work on a document in the state `pending` has begun.
        CREATE TABLE attempt (
            document_id TEXT PRIMARY KEY REFERENCES document (id),
            count INTEGER NOT NULL
        );
        -- Moves that the user has to hear about if they did not happen.
        CREATE TABLE noted_move (
            entry_id TEXT PRIMARY KEY REFERENCES journal (id)
        );
        CREATE TABLE waiting_file (
            number INTEGER PRIMARY KEY,
            name TEXT NOT NULL,
            file_id INTEGER NOT NULL,
            cause TEXT NOT NULL,
            since REAL NOT NULL
        );
        """

    private static let opening = """
        -- How often a parser got this version of a file without coming to an end.
        CREATE TABLE opening (
            file_id INTEGER PRIMARY KEY,
            size INTEGER NOT NULL,
            modified REAL NOT NULL,
            count INTEGER NOT NULL
        );
        """

    /// What the user has to know about a new database that took the place of another one. Depends on nothing.
    private static let replacement = """
        CREATE TABLE replacement (
            number INTEGER PRIMARY KEY,
            replaced_at REAL NOT NULL,
            cause TEXT NOT NULL,
            has_all_folders INTEGER NOT NULL,
            is_rebuilt INTEGER NOT NULL,
            is_confirmed INTEGER NOT NULL
        );
        """
}
