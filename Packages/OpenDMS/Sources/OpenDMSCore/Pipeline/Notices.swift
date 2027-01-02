import Foundation

/// Something that the user has to know or decide. It stays until it is settled, also after a restart.
public enum Notice: Equatable, Sendable {
    /// After a restart of the Mac, the file was where it had been before. The document is in review.
    case foundAtOldPlace(DocumentID)
    /// There is another file in the place of the document. It is in review.
    case fileReplaced(DocumentID)
    /// Another folder has the place of this one, so it left the list. The user says where it is, or
    /// removes it.
    case folderLost(FolderID, lastPath: String)
    /// It is nowhere in the library. The user says where it is, or removes it.
    case folderMissing(FolderID)
    /// Nobody can say where it is, see `FolderCheck.unchecked`. Nothing is filed into it.
    case folderUnchecked(FolderID)
    /// This move waits until another app lets the file go, and every other move waits with it.
    case moveWaitsForOtherApp(JournalEntry)
    /// An interrupted move that cannot be settled yet, for example because something has to be
    /// downloaded. Until then, the document stays where it is, and no folder can be renamed.
    case moveUnfinished(JournalEntry)
    /// Since a restart of the Mac, nobody could check whether this move is on the disk.
    case moveUnchecked(JournalEntry)
    /// An interrupted or lost move did not happen. The document or folder is where it was before.
    case moveNotDone(JournalEntry)
    /// After an interrupted move, the document or folder is at neither of its two places.
    case notFoundAfterMove(JournalEntry)
    /// Not ready for more than 10 minutes.
    case fileWaits(WaitingFile)
    /// Another name of a file that is a document already. Only one of them is processed.
    case sameFile(name: String, DocumentID)
    /// The system or the model works on this document for much too long and does not react. If it does not
    /// disappear, the user has to quit the app and open it again, and the interface should say so. Until then,
    /// the others go on as far as they can. If it is the model, they wait, and this is the only such notice.
    case workNeverEnds(DocumentID)
    /// Library or inbox is only in iCloud. Its download was requested, and everything waits.
    case waitingForMainFolders
}

/// What the last search for the folders could not settle, and the folders as they were then.
struct CheckedFolders: Sendable {
    let check: FolderCheck
    let folders: [Folder]

    /// False if the user has said since where the folder is, or has removed it.
    func isAbout(_ folder: Folder) -> Bool {
        folder.isActive && folders.contains { $0.id == folder.id && $0.path == folder.path && $0.fileID == folder.fileID }
    }
}

/// Finds out which notices there are. Almost all follow from the store, so none can be missed.
struct Notices: Sendable {
    /// How long a move may take before the user hears of it.
    static let patience: TimeInterval = 10

    let store: any Store
    let filer: Filer
    let now: @Sendable () -> Date

    /// - Parameters:
    ///   - checked: `nil` if nobody has looked for the folders yet.
    ///   - secondNames: What the last scan found.
    func all(_ checked: CheckedFolders?, secondNames: [Intake.SecondName]) async throws -> [Notice] {
        let now = now()
        return try await moves(now) + folders(checked) + documents()
            + store.waitingFiles().filter { $0.isOverdue(now) }.map { .fileWaits($0) }
            + secondNames.map { .sameFile(name: $0.name, $0.document) }
    }

    private func documents() throws -> [Notice] {
        try store.documents(in: [.review, .pending]).flatMap { document in
            document.reasons.compactMap { reason -> Notice? in
                switch reason {
                case .foundAtOldPlace: .foundAtOldPlace(document.id)
                case .fileReplaced: .fileReplaced(document.id)
                default: nil
                }
            }
        }
    }

    private func folders(_ checked: CheckedFolders?) throws -> [Notice] {
        try store.folders().compactMap { folder in
            if let path = folder.lostPath { return .folderLost(folder.id, lastPath: path) }
            guard let checked, checked.isAbout(folder) else { return nil }
            if checked.check.missing.contains(folder.id) { return .folderMissing(folder.id) }
            return checked.check.unchecked.contains(folder.id) ? .folderUnchecked(folder.id) : nil
        }
    }

    // MARK: Moves

    private func moves(_ now: Date) async throws -> [Notice] {
        let before = Set(try store.plannedEntries().map(\.id))
        let running = await filer.runningMove
        // One that ended in between is not open anymore, and one that began is no interrupted one.
        let planned = try store.plannedEntries().filter { before.contains($0.id) && $0.id != running?.id }
        let unchecked = try store.entriesToCheck(), open = Set((planned + unchecked).map(\.id))
        var notices = planned.map(Notice.moveUnfinished) + unchecked.map(Notice.moveUnchecked)
        if let running, now.timeIntervalSince(running.createdAt) >= Self.patience {
            notices.insert(.moveWaitsForOtherApp(running), at: 0)
        }
        return try notices + store.notedMoves().filter { !open.contains($0.id) }.compactMap(result)
    }

    /// To be called before `Recovery`, which reports everything only once.
    ///
    /// - Returns: False if there is nothing for it to do.
    func noteOpenMoves() throws -> Bool {
        let open = try store.plannedEntries() + store.entriesToCheck()
        if !open.isEmpty { try store.noteMoves(open.map(\.id)) }
        return !open.isEmpty
    }

    /// Forgets the moves of which the user need not know.
    func forgetSettledMoves() throws {
        let open = Set(try (store.plannedEntries() + store.entriesToCheck()).map(\.id))
        let settled = try store.notedMoves().filter { try !open.contains($0.id) && result(of: $0) == nil }
        if !settled.isEmpty { try store.forgetMoves(settled.map(\.id)) }
    }

    /// `nil` if it happened in the end, or if the document is in review or will be read again.
    private func result(of entry: JournalEntry) throws -> Notice? {
        guard entry.state == .notMoved || entry.state == .failed else { return nil }
        let later = try entry.documentID.map(store.journal) ?? store.entries(after: entry.sequence).filter {
            $0.documentID == nil && $0.folderID == entry.folderID
        }
        if later.contains(where: { $0.sequence > entry.sequence && $0.state == .done }) { return nil }
        guard let id = entry.documentID else { return entry.state == .failed ? .notFoundAfterMove(entry) : .moveNotDone(entry) }
        return switch try store.document(id)?.state {
        case .missing: .notFoundAfterMove(entry)
        case .filed, .leftInInbox: .moveNotDone(entry)
        default: nil
        }
    }
}
