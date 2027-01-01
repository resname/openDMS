import Foundation

/// The index and the journal. Every method is one transaction, and what it wrote is on the
/// disk when it returns.
public protocol Store: Sendable {
    /// Also those that the user took out of the list, because documents refer to them.
    func folders() throws -> [Folder]
    /// Not for a new path: what is inside would stay behind. See `saveAll`.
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
    /// If `folder` has a new path, everything inside moves along: see `FolderPathChange`. An
    /// entry that becomes `done` is noted for `entriesToCheck`.
    func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws
    /// Newest first: the moves that were `done` before the Mac was restarted. A power failure
    /// can have undone them on the disk. Each one is returned until `finishCheck` ends its check.
    func entriesToCheck() throws -> [JournalEntry]
    /// Ends the check of finished moves and saves what changed with them, all or nothing.
    ///
    /// - Parameters:
    ///   - notMoved: Those of the entries that did not reach the disk. This is the only way to
    ///     change a closed entry. Throws if one is not noted for a check anymore.
    ///   - folders: With their real paths. All change at once, so they can swap them. One
    ///     that was inside another one comes before it.
    func finishCheck(of entries: [JournalID], notMoved: [JournalID], document: Document?, folders: [Folder]) throws
    /// Oldest first.
    func plannedEntries() throws -> [JournalEntry]
    /// Newest first.
    func journal(for document: DocumentID) throws -> [JournalEntry]
    /// Newest first, only entries older than `sequence`.
    func journal(before sequence: Int64?, limit: Int) throws -> [JournalEntry]
}

extension Store {
    /// Saves folders with their real paths, all or nothing, and everything inside moves along.
    ///
    /// - Parameters:
    ///   - before: All folders with their old paths.
    ///   - checked: Finished renames that nobody has to look at anymore.
    func saveAll(_ folders: [Folder], before: [Folder], checked: [JournalID] = []) throws {
        try finishCheck(of: checked, notMoved: [], document: nil, folders: folders.innermostFirst(in: before))
    }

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

    /// Newest first.
    func entries(after sequence: Int64) throws -> [JournalEntry] {
        var newer: [JournalEntry] = []
        _ = try firstEntry {
            if $0.sequence > sequence { newer.append($0) }
            return $0.sequence <= sequence
        }
        return newer
    }
}
