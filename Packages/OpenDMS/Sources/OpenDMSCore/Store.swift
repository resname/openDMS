import Foundation

/// Why the store could not do something. It never says anything about the content.
public enum StoreError: Error, Equatable {
    /// The database cannot be read anymore, or something in it cannot. Keep it and build a new one.
    case damaged
    /// A newer version of the app has used the database, and only that one can read it. Nothing was
    /// changed. Nothing is damaged either: the user has to start the newer version.
    case newerVersion
    /// The disk is full. Nothing was changed.
    case noSpace
    /// It cannot be reached now, for example because another program uses it or it may not be read.
    case unavailable(Int32)
    /// It works, but does not take this value.
    case refused(Int32)
}

/// That the app has a new database, and what it does not know anymore.
public struct DatabaseReplacement: Equatable, Sendable {
    public enum Cause: String, Sendable {
        /// Only the search index or the texts were damaged. Nothing is lost. The app has built the index
        /// again, and `Librarian.readTexts` reads the texts again if they are missing.
        case damagedSearchIndex
        /// The database was damaged. It is next to the new one, which got only the folders.
        case damaged
        /// Nothing was in the file. Either it was lost, or the very first start of the app was
        /// interrupted: then nobody has chosen a library yet, and there is nothing to tell or to build.
        /// In that case, the app calls `confirmReplacement` and `finishRebuild` itself.
        case empty
    }

    public let date: Date
    public let cause: Cause
    /// False if some folders could not be saved. Then the user has to look through the list and add
    /// them before the index is built.
    public let hasAllFolders: Bool
    /// Whether `Librarian.rebuildIndex` has gone through all folders since.
    public let isRebuilt: Bool

    public init(date: Date, cause: Cause, hasAllFolders: Bool, isRebuilt: Bool) {
        self.date = date
        self.cause = cause
        self.hasAllFolders = hasAllFolders
        self.isRebuilt = isRebuilt
    }
}

/// The index and the journal. Every method is one transaction, and what it wrote is on the
/// disk when it returns. Methods throw `StoreError` if the database is the reason.
public protocol Store: Sendable {
    /// Also those that the user took out of the list, because documents refer to them.
    func folders() throws -> [Folder]
    /// Not for a new path: what is inside would stay behind. See `saveAll`.
    func save(_ folder: Folder) throws
    func document(_ id: DocumentID) throws -> Document?
    func save(_ document: Document) throws
    /// For a file with other content: also removes the text, so that no search finds the old one.
    func saveWithoutText(_ document: Document) throws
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
    ///
    /// If the document has another checksum than before, its text is removed, see `saveWithoutText`.
    func finish(_ id: JournalID, state: JournalEntry.State, document: Document?, folder: Folder?) throws
    /// Newest first: the moves that were `done` before the Mac was restarted. A power failure
    /// can have undone them on the disk. Each one is returned until `finishCheck` ends its check.
    func entriesToCheck() throws -> [JournalEntry]
    /// Ends the check of finished moves and saves what changed with them, all or nothing.
    ///
    /// - Parameters:
    ///   - notMoved: Those of the entries that did not reach the disk. This is the only way to
    ///     change a closed entry. Throws if one is not noted for a check anymore. Decisions about the
    ///     same document that were made after such a move never count again.
    ///   - folders: With their real paths. All change at once, so they can swap them. One
    ///     that was inside another one comes before it.
    func finishCheck(of entries: [JournalID], notMoved: [JournalID], document: Document?, folders: [Folder]) throws
    /// Oldest first.
    func plannedEntries() throws -> [JournalEntry]
    /// Newest first.
    func journal(for document: DocumentID) throws -> [JournalEntry]
    /// Newest first, only entries older than `sequence`.
    func journal(before sequence: Int64?, limit: Int) throws -> [JournalEntry]

    /// Replaces the text of a document that is saved already, also in the search index. Its metadata
    /// gets into the index with `save`.
    func saveText(_ pages: [PageText], for id: DocumentID) throws
    /// In the order of the pages. Empty if no text was saved.
    func text(of id: DocumentID) throws -> [PageText]
    /// Documents in the library, filed or in review, for which no text was saved. Always in the same order.
    ///
    /// - Parameter last: Only those behind this one.
    func documentsWithoutText(after last: DocumentID?, limit: Int) throws -> [Document]
    /// Documents in any state that contain every word of the query, or a longer one that starts
    /// with it, in text, title, sender, type or tags. Best first. Case, diacritics and all other
    /// characters of the query make no difference. Only the first 20 words count.
    ///
    /// One search runs at a time. It never holds up other calls, and it stops with an error when its
    /// task is cancelled.
    func search(_ query: String, limit: Int) async throws -> [SearchHit]

    /// Keeps earlier suggestions for the same document.
    func save(_ suggestion: StoredSuggestion) throws
    func latestSuggestion(for id: DocumentID) throws -> StoredSuggestion?

    /// Keeps earlier decisions about the same document, because an undo can bring one back. To be
    /// called before the move that carries it out: a decision counts only when the document is where
    /// it says, and the store finds its move among the later ones.
    func save(_ decision: Decision) throws
    /// Oldest first, also those that do not count.
    func decisions() throws -> [Decision]
    /// The newest one about this document, also if it does not count, for example because its move failed.
    func latestDecision(for id: DocumentID) throws -> Decision?
    /// What the app learns from, newest first: the decisions that count, without folders that the
    /// user took out of the list.
    func confirmedFilings() throws -> [ConfirmedFiling]
    /// The documents of `confirmedFilings` that have the most unusual words in common with the
    /// text. Best first.
    func similarFiled(to text: String, limit: Int) throws -> [DocumentID]

    /// To be called before a document is processed, so that the count is there even if the work ends
    /// the app. It is gone as soon as the document is saved in another state than `pending`.
    ///
    /// - Returns: How often the work has begun, this time included.
    func countAttempt(for id: DocumentID) throws -> Int
    func attempts(for id: DocumentID) throws -> Int
    /// Lowers the count after an attempt that says nothing about the document, or after the document
    /// has changed. Does nothing if nothing was counted.
    func setAttempts(_ count: Int, for id: DocumentID) throws

    /// To be called before the content of a file is parsed for the first time, when it is no document yet.
    /// Another version of the file counts from the beginning.
    ///
    /// - Returns: How often it has begun without an end, this time included.
    func countOpening(of file: FileEntry) throws -> Int
    func openings(of file: FileEntry) throws -> Int
    /// To be called at the end, whatever came out.
    func forgetOpenings(of file: FileEntry) throws

    /// Remembers moves that the user has to hear about if they did not happen. To be called before
    /// `Recovery` closes their entries, so that nothing is missed if the app ends in between.
    func noteMoves(_ entries: [JournalID]) throws
    /// Newest first, as the journal has them now.
    func notedMoves() throws -> [JournalEntry]
    func forgetMoves(_ entries: [JournalID]) throws

    /// In the order in which they were saved.
    func waitingFiles() throws -> [WaitingFile]
    /// Replaces all of them.
    func save(_ waitingFiles: [WaitingFile]) throws

    /// What the user has to know, and whether there is still something to do. To be asked after each
    /// start. `nil` if the database was never replaced, or if everything about it is settled: the index
    /// was built again, and the user knows.
    func replacement() throws -> DatabaseReplacement?
    /// Notes that the index was built again. `Librarian.rebuildIndex` does that.
    func finishRebuild() throws
    /// Notes that the user has read what is lost.
    func confirmReplacement() throws
}

public struct SearchHit: Equatable, Sendable {
    public let documentID: DocumentID
    /// What was found is `.stronglyEmphasized`.
    public let excerpt: AttributedString

    public init(documentID: DocumentID, excerpt: AttributedString) {
        self.documentID = documentID
        self.excerpt = excerpt
    }
}

/// What a model answered.
public struct StoredSuggestion: Codable, Equatable, Sendable {
    public let documentID: DocumentID
    /// `nil` if there was no usable answer.
    public let suggestion: Suggestion?
    public let modelID, promptVersion: String
    public let seconds: Double
    public let createdAt: Date

    public init(
        documentID: DocumentID, suggestion: Suggestion?, modelID: String, promptVersion: String, seconds: Double,
        createdAt: Date
    ) {
        self.documentID = documentID
        self.suggestion = suggestion
        self.modelID = modelID
        self.promptVersion = promptVersion
        self.seconds = seconds
        self.createdAt = createdAt
    }
}

/// What the user confirmed or corrected. Never save one for a document that was filed automatically:
/// the app would learn from its own mistakes.
public struct Decision: Codable, Equatable, Sendable {
    public let documentID: DocumentID
    public let folderID: FolderID
    public let metadata: DocumentMetadata
    /// Whether the suggestion was right without a correction.
    public let folderCorrect, dateCorrect, senderCorrect: Bool
    public let decidedAt: Date
    /// Whether the file has to be moved or renamed for it. Then it counts only after that has happened,
    /// also if the document is in the right folder already.
    public let needsMove: Bool
    /// Whether it counts. When reading, the store finds out: it is the newest decision about the
    /// document whose move was not undone, the document is filed in its folder, no move is open, and
    /// the document was not filed automatically since.
    ///
    /// So after an undone correction the decision before it counts again, but not after one that
    /// failed: the user still thinks that the old folder is wrong. What the user has said after the undone
    /// one and without a move, for example about the type, no longer counts either. The same if the
    /// move was lost, see `finishCheck`.
    public var isActive: Bool

    public init(
        documentID: DocumentID, folderID: FolderID, metadata: DocumentMetadata, folderCorrect: Bool, dateCorrect: Bool,
        senderCorrect: Bool, decidedAt: Date, needsMove: Bool = false, isActive: Bool = true
    ) {
        self.documentID = documentID
        self.folderID = folderID
        self.metadata = metadata
        self.folderCorrect = folderCorrect
        self.dateCorrect = dateCorrect
        self.senderCorrect = senderCorrect
        self.decidedAt = decidedAt
        self.needsMove = needsMove
        self.isActive = isActive
    }
}

/// Where the user wanted a document. One per document.
public struct ConfirmedFiling: Equatable, Sendable {
    public let documentID: DocumentID
    public let folderID: FolderID
    public let sender: String?
    public let documentType, title: String

    public init(documentID: DocumentID, folderID: FolderID, sender: String?, documentType: String, title: String) {
        self.documentID = documentID
        self.folderID = folderID
        self.sender = sender
        self.documentType = documentType
        self.title = title
    }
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
