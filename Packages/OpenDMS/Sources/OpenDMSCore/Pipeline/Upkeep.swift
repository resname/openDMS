import Foundation

/// Settles interrupted moves and looks for the folders, so that the index is right before something is
/// filed. What the user has to know of it is kept for the notices.
struct Upkeep: Sendable {
    let folders: FolderService
    private let store: any Store
    private let recovery: Recovery
    private let notices: Notices
    private let log: @Sendable (EngineEvent) -> Void
    /// What the last search for the folders could not settle.
    private(set) var folderCheck: FolderCheck?

    init(_ parts: EngineParts) {
        store = parts.store
        folders = FolderService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
        recovery = Recovery(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
        notices = Notices(store: parts.store, filer: parts.filer, now: parts.now)
        log = parts.log
    }

    func notices(_ findings: Intake.Findings) async throws -> [Notice] {
        try await notices.all(folderCheck, secondNames: findings.secondNames)
    }

    /// - Returns: How many moves are still open or not checked. `nil` if there was nothing to do.
    /// - Throws: Only an error that concerns everything.
    func recover() async throws -> Int? {
        guard try notices.noteOpenMoves() else { return nil }
        var outcomes: [RecoveryOutcome] = [], interruption: (any Error)?
        do {
            outcomes = try await recovery.run()
        } catch let error as RecoveryInterrupted {
            (outcomes, interruption) = (error.outcomes, error.underlyingError)
        }
        try notices.forgetSettledMoves()
        let open = try store.plannedEntries().count + store.entriesToCheck().count
        log(.recovered(outcomes: outcomes.count, open: open))
        if let interruption {
            if interruption.concernsEverything { throw interruption }
            // It is about one entry only, and the others must not wait for it.
            log(.failed(String(describingWithoutContent: interruption)))
        }
        return open
    }

    /// - Returns: False if something could not be checked, and it is worth looking again soon. For a folder
    ///   in iCloud, each look loads the names of one more level.
    /// - Throws: Only an error that concerns everything.
    mutating func checkFolders() async throws -> Bool {
        let folders = folders
        do {
            let check = try await folders.refresh()
            folderCheck = check
            return check.unchecked.isEmpty
        } catch let error as FilingError where !error.concernsEverything {
            // A rename is open, or a folder needs the user. What was known before still holds.
            return false
        }
    }
}

extension Error {
    /// False if only one document, move or folder is the reason. Then the others go on.
    var concernsEverything: Bool {
        switch self as any Error {
        case FilingError.store, is FileStoreError: true
        case StoreError.refused: false
        default: self is StoreError
        }
    }
}
