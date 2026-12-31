import Foundation

/// The index and the journal. Every method is one transaction, and what it wrote is on the
/// disk when it returns.
public protocol Store: Sendable {
    /// Also those that the user took out of the list, because documents refer to them.
    func folders() throws -> [Folder]
    func save(_ folder: Folder) throws
    func document(_ id: DocumentID) throws -> Document?
    func save(_ document: Document) throws
    /// If several documents had this file ID, the newest that is not missing.
    func document(fileID: UInt64) throws -> Document?
    func documents(sha256: String) throws -> [Document]
    func documents(in states: Set<DocumentState>) throws -> [Document]

    /// Returns the entry with its `sequence`, which the store assigns. A later entry always
    /// has a higher one.
    func append(_ entry: JournalEntry) throws -> JournalEntry
    /// Throws if the entry is not `planned` anymore.
    func retarget(_ id: JournalID, to target: Location) throws
    /// Closes a planned entry and saves what changed with it, all or nothing. Throws if the
    /// entry is not `planned` anymore.
    ///
    /// If `folder` has a new path, everything inside moves along: see `FolderPathChange`.
    func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws
    /// Oldest first.
    func plannedEntries() throws -> [JournalEntry]
    /// Newest first.
    func journal(for document: DocumentID) throws -> [JournalEntry]
    /// Newest first, only entries older than `sequence`.
    func journal(before sequence: Int64?, limit: Int) throws -> [JournalEntry]
}

extension Store {
    /// Goes through the whole journal, newest first.
    func firstEntry(where matches: (JournalEntry) -> Bool) throws -> JournalEntry? {
        var sequence: Int64?
        while true {
            let entries = try journal(before: sequence, limit: 200)
            if let match = entries.first(where: matches) { return match }
            guard let last = entries.last else { return nil }
            sequence = last.sequence
        }
    }
}
