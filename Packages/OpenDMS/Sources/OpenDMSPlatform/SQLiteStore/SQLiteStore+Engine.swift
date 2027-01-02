import Foundation
import GRDB
import OpenDMSCore

/// What the engine has to know after the app has ended, for whatever reason.
extension SQLiteStore {
    public func countAttempt(for id: DocumentID) throws -> Int {
        try write { db in
            try db.execute(
                sql: "INSERT INTO attempt (document_id, count) VALUES (?, 1) ON CONFLICT (document_id) DO UPDATE SET count = count + 1",
                arguments: [id.rawValue.uuidString])
            return try Self.attempts(for: id, db)
        }
    }

    public func attempts(for id: DocumentID) throws -> Int { try read { try Self.attempts(for: id, $0) } }

    private static func attempts(for id: DocumentID, _ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT count FROM attempt WHERE document_id = ?", arguments: [id.rawValue.uuidString]) ?? 0
    }

    public func setAttempts(_ count: Int, for id: DocumentID) throws {
        // Without a row, the document is not `pending` anymore, and there is nothing to count.
        try write { db in
            try db.execute(
                sql: "UPDATE attempt SET count = ? WHERE document_id = ?", arguments: [max(count, 0), id.rawValue.uuidString])
        }
    }

    public func countOpening(of file: FileEntry) throws -> Int {
        try write { db in
            let count = try Self.openings(of: file, db) + 1
            try Self.insert(into: "opening", [
                "file_id": Int64(bitPattern: file.fileID), "size": file.size,
                "modified": file.modified.timeIntervalSinceReferenceDate, "count": count,
            ], db, orElse: "ON CONFLICT DO UPDATE SET size = excluded.size, modified = excluded.modified, count = excluded.count")
            return count
        }
    }

    public func openings(of file: FileEntry) throws -> Int { try read { try Self.openings(of: file, $0) } }

    public func forgetOpenings(of file: FileEntry) throws {
        try write { try $0.execute(sql: "DELETE FROM opening WHERE file_id = ?", arguments: [Int64(bitPattern: file.fileID)]) }
    }

    private static func openings(of file: FileEntry, _ db: Database) throws -> Int {
        try Int.fetchOne(
            db, sql: "SELECT count FROM opening WHERE file_id = ? AND size = ? AND modified = ?",
            arguments: [Int64(bitPattern: file.fileID), file.size, file.modified.timeIntervalSinceReferenceDate]) ?? 0
    }

    public func noteMoves(_ entries: [JournalID]) throws {
        try write { db in
            for id in entries {
                try Self.insert(into: "noted_move", ["entry_id": id.rawValue.uuidString], db, orElse: "ON CONFLICT DO NOTHING")
            }
        }
    }

    public func notedMoves() throws -> [JournalEntry] {
        try entries("WHERE id IN (SELECT entry_id FROM noted_move) ORDER BY sequence DESC")
    }

    public func forgetMoves(_ entries: [JournalID]) throws {
        try write { db in
            for id in entries {
                try db.execute(sql: "DELETE FROM noted_move WHERE entry_id = ?", arguments: [id.rawValue.uuidString])
            }
        }
    }

    public func waitingFiles() throws -> [WaitingFile] {
        try read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM waiting_file ORDER BY number").map { row in
                WaitingFile(
                    name: try row.value("name"), fileID: try row.fileID() ?? 0, cause: try row.value("cause"),
                    since: Date(timeIntervalSinceReferenceDate: try row.value("since")))
            }
        }
    }

    public func save(_ waitingFiles: [WaitingFile]) throws {
        try write { db in
            try db.execute(sql: "DELETE FROM waiting_file")
            for file in waitingFiles {
                try Self.insert(into: "waiting_file", [
                    "name": file.name.precomposedStringWithCanonicalMapping, "file_id": Int64(bitPattern: file.fileID),
                    "cause": file.cause.rawValue, "since": file.since.timeIntervalSinceReferenceDate,
                ], db)
            }
        }
    }
}
