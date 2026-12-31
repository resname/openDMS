import Foundation

/// What became of a move that was interrupted.
public enum RecoveryOutcome: Equatable, Sendable {
    /// It had happened. Journal and index say so now.
    case completed(JournalID)
    /// It had not happened, but the user had confirmed it. It was done again with a new entry.
    case repeated(JournalID)
    /// It had not happened. The document is `pending` and has to be processed again.
    case reprocess(DocumentID)
    /// It had not happened, or could not be repeated. The file is where it was before. Also if
    /// a folder cannot be read, so that nobody can say whose file is there.
    case leftInPlace(JournalID)
    /// There is a file at both places. The document is in review.
    case bothFound(JournalID)
    /// The document or folder is at neither place, or cannot be seen there. The paths are for a
    /// warning.
    case neitherFound(JournalID, source: String, target: String)
}

/// The store failed for at least one entry, which is still planned.
public struct RecoveryInterrupted: Error {
    /// Of the other entries. They are settled, so no later run reports them again.
    public let outcomes: [RecoveryOutcome]
    /// The first error of the store.
    public let underlyingError: any Error
}

/// Closes the journal entries that a crash left behind. Runs at launch, before anything else.
///
/// It can be interrupted at any point and simply run again.
public struct Recovery: Sendable {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let finder: FileFinder

    public init(files: any FileStore, store: any Store, roots: Roots, filer: Filer) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        finder = FileFinder(files: files, store: store, roots: roots)
    }

    /// An entry stays planned and has no outcome if its file or a folder has to be downloaded
    /// first, if a file changes at this moment, or if library or inbox disappear meanwhile. Run
    /// this again later. Anything else closes it, because an open entry blocks its document and
    /// every folder rename.
    ///
    /// - Throws: `RecoveryInterrupted` if the store fails for an entry, but only after all others
    ///   and with their outcomes. Before the first entry, `FilingError.store` if library or inbox
    ///   is not there or cannot be read, or the error of the store itself.
    public func run() async throws -> [RecoveryOutcome] {
        try await filer.exclusively {
            let entries = try store.plannedEntries()
            if entries.isEmpty { return [] }
            try finder.checkRoots()
            var outcomes: [RecoveryOutcome] = []
            var storeError: (any Error)?
            for entry in entries {
                // One problem must not stop the others, and `planned` keeps note of it.
                do {
                    outcomes.append(try await settle(entry))
                } catch is FileStoreError, is FilingError {
                    continue
                } catch {
                    storeError = storeError ?? error
                }
            }
            if let storeError { throw RecoveryInterrupted(outcomes: outcomes, underlyingError: storeError) }
            return outcomes
        }
    }

    private func settle(_ entry: JournalEntry) async throws -> RecoveryOutcome {
        if let newer = try newerEntry(than: entry) {
            // Recovery was interrupted while it repeated this one. The newer entry counts.
            try store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
            return newer.state == .planned || newer.state == .done ? .repeated(entry.id) : .leftInPlace(entry.id)
        }
        let folders = try store.folders()
        let source = roots.url(for: entry.source, folders: folders), target = roots.url(for: entry.target, folders: folders)
        switch try await find(entry, source: source, target: target) {
        case .target(let item):
            if entry.documentID == nil {
                _ = try await filer.completeRename(entry, as: item)
            } else {
                _ = try await filer.completeMove(entry, as: item, sha256: try await currentChecksum(of: item, entry))
            }
            return .completed(entry.id)
        case .source:
            return try await settleUnmoved(entry)
        case .somethingAtSource:
            let document = entry.source.isInInbox ? try await filer.documentForReview(of: entry, .moveFailed) : nil
            try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
            return .leftInPlace(entry.id)
        case .both:
            let document = try await filer.documentForReview(of: entry, .bothCopiesFound)
            try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
            return .bothFound(entry.id)
        case .neither:
            // Without the disk, everything would look like this.
            try finder.checkRoots()
            var document = try entry.documentID.flatMap(store.document)
            document?.state = .missing
            try store.finish(entry.id, state: .failed, document: document, folder: nil)
            return .neitherFound(entry.id, source: text(source, entry.source), target: text(target, entry.target))
        }
    }

    // MARK: Only the original

    private func settleUnmoved(_ entry: JournalEntry) async throws -> RecoveryOutcome {
        switch (entry.kind, entry.trigger) {
        case (.filing, .user), (.folderRename, _): return try await repeatMove(entry)
        case (.filing, .automatic): return try reprocess(entry)
        case (.correction, _), (.undo, _):
            try store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
            return .leftInPlace(entry.id)
        }
    }

    /// The old entry is closed last. If this is interrupted, `newerEntry` tells the next run
    /// how far it got, and the decision of the user is not lost.
    private func repeatMove(_ entry: JournalEntry) async throws -> RecoveryOutcome {
        do {
            if let id = entry.documentID {
                _ = try await filer.perform(
                    id, to: entry.target, kind: entry.kind, trigger: entry.trigger, undoes: nil, repeating: entry.id)
            } else if let id = entry.folderID, case .library(let path) = entry.target,
                      let name = RelativePath(path)?.names.last {
                _ = try await filer.renameFolder(id, to: name, kind: entry.kind, undoes: nil, repeating: entry.id)
            }
        } catch {
            if let newer = try newerEntry(than: entry) {
                if newer.state == .planned { throw error }
                // It failed again, and the new entry says why.
                try store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
                return .leftInPlace(entry.id)
            }
            switch error {
            case FilingError.contentChanged:
                return try reprocess(entry)
            // Wait for a download, or for the end of another entry.
            case FileStoreError.notLocal, FilingError.unfinished:
                throw error
            // For example a folder that is gone or cannot be read, or a name that is not allowed.
            // Nobody knows if trying again would ever help, and an open entry blocks others.
            case is FileStoreError, is FilingError:
                try finder.checkRoots()
                let document = try await filer.documentForReview(of: entry, .moveFailed)
                try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
                return .leftInPlace(entry.id)
            default:
                throw error
            }
        }
        try store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
        return .repeated(entry.id)
    }

    /// While an entry is planned, only `repeatMove` adds another one for the same item.
    private func newerEntry(than entry: JournalEntry) throws -> JournalEntry? {
        let newest = try store.firstEntry {
            $0.sequence <= entry.sequence
                || ($0.documentID == entry.documentID && (entry.documentID != nil || $0.folderID == entry.folderID))
        }
        return newest.flatMap { $0.sequence > entry.sequence ? $0 : nil }
    }

    private func reprocess(_ entry: JournalEntry) throws -> RecoveryOutcome {
        guard let id = entry.documentID, var document = try store.document(id) else { throw FilingError.sourceMissing }
        if document.reasons.contains(.returnedByUndo) {
            // Processing it again could file it automatically. That is up to the user.
            document.state = .review
            try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
            return .leftInPlace(entry.id)
        }
        document.state = .pending
        document.reasons = []
        try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
        return .reprocess(id)
    }

    // MARK: Looking

    private enum Finding {
        case source, target(FileEntry), both, neither
        /// Only there, but nobody can say if it is the original.
        case somethingAtSource
    }

    /// Something that cannot be read never leads to a guess, and never keeps the entry open: then
    /// it only counts where there is anything at all.
    private func find(_ entry: JournalEntry, source: URL?, target: URL?) async throws -> Finding {
        do {
            return try await identify(entry, source: source, target: target)
        } catch let error as FileStoreError where error != .notLocal {
            try finder.checkRoots()
            func isAnything(at url: URL?) -> Bool { url.flatMap { try? files.entry(at: $0) } != nil }
            return switch (isAnything(at: source), isAnything(at: target)) {
            case (true, true): .both
            case (true, false): .somethingAtSource
            case (false, _): .neither
            }
        }
    }

    /// File IDs come first. The same content is not enough: the same page can be scanned twice.
    ///
    /// - Throws: If something cannot be read that could change the answer.
    private func identify(_ entry: JournalEntry, source: URL?, target: URL?) async throws -> Finding {
        let (atSource, sourceProblem) = try look(at: source), (atTarget, targetProblem) = try look(at: target)
        // Also if its content was changed meanwhile.
        if let source, let atSource, hasID(atSource, of: entry) {
            // It did not move, and can be repeated as soon as the folder of the target is here.
            if targetProblem == .notLocal { throw FileStoreError.notLocal }
            return try compare(atSource, at: source, atTarget, at: target)
        }
        // A move keeps the ID, so this is the same item, even if it was edited afterwards.
        if let atTarget, hasID(atTarget, of: entry) { return .target(atTarget) }
        let problems = [sourceProblem, targetProblem].compactMap { $0 }
        if let problem = problems.first(where: { $0 != .notLocal }) ?? problems.first { throw problem }
        // iCloud can give a file a new ID when it downloads it again. Then its content counts,
        // unless the file with the ID is somewhere else.
        guard entry.documentID != nil, try finder.file(withID: entry.fileID) == nil else { return .neither }
        let folders = try store.folders()
        if let source, let atSource, try await hasContent(atSource, of: entry, folders) {
            return try compare(atSource, at: source, atTarget, at: target)
        }
        if let atTarget { return try await hasContent(atTarget, of: entry, folders) ? .target(atTarget) : .neither }
        // Outside the inbox, an app may have replaced the file when it saved an edited document.
        if let atSource, atSource.kind != nil, !entry.source.isInInbox,
           try !finder.belongsToAnother(atSource, than: entry.documentID, folders) { return .source }
        return .neither
    }

    private func look(at url: URL?) throws -> (FileEntry?, problem: FileStoreError?) {
        do { return (try url.flatMap { try finder.entry(at: $0) }, nil) } catch let error as FileStoreError { return (nil, error) }
    }

    /// The original is at the source. Anything at the target counts, also another document.
    private func compare(_ original: FileEntry, at source: URL, _ item: FileEntry?, at target: URL?) throws -> Finding {
        guard let item, let target else { return .source }
        guard item.fileID == original.fileID else { return .both }

        // One file for both names, for example because only upper and lower case differ. The
        // directory knows its real name. Two names are a hard link.
        let folders = try [source, target].map { try files.entry(at: $0.deletingLastPathComponent())?.fileID }
        guard folders[0] == folders[1] else { return .both }
        let names = try files.list(target.deletingLastPathComponent())
            .filter { $0.fileID == item.fileID }.map { composedName($0.url) }
        if names.count > 1 { return .both }
        return names.first?.unicodeScalars.elementsEqual(composedName(target).unicodeScalars) == true ? .target(item) : .source
    }

    private func composedName(_ url: URL) -> String { url.lastPathComponent.precomposedStringWithCanonicalMapping }

    private func hasID(_ item: FileEntry, of entry: JournalEntry) -> Bool {
        item.fileID == entry.fileID && item.isDirectory == (entry.documentID == nil)
    }

    /// The document may have been edited since the entry was written. If its content is only in
    /// iCloud or cannot be read, it counts as unchanged with the same size. Otherwise this is
    /// `nil`, and the next move computes it.
    private func currentChecksum(of item: FileEntry, _ entry: JournalEntry) async throws -> String? {
        let known = item.size == entry.size ? entry.sha256 : nil
        if !item.isLocal { return known }
        let sha256: String
        do {
            sha256 = try await files.sha256(of: item.url)
        } catch let error as FileStoreError where error != .notFound && error != .notLocal {
            return known
        }
        // Size and checksum have to belong together. The next run tries again.
        guard try files.entry(at: item.url) == item else { throw FilingError.contentChanged }
        return sha256
    }

    /// - Parameter item: Has another file ID, so it can also be the file of another document.
    private func hasContent(_ item: FileEntry, of entry: JournalEntry, _ folders: [Folder]) async throws -> Bool {
        guard item.isLocal, item.size == entry.size, item.kind != nil,
              try await files.sha256(of: item.url) == entry.sha256
        else { return false }
        return try !finder.belongsToAnother(item, than: entry.documentID, folders)
    }

    private func text(_ url: URL?, _ location: Location) -> String {
        if let url { return url.path(percentEncoded: false).precomposedStringWithCanonicalMapping }
        return switch location {
        case .inbox(let path), .folder(_, let path), .library(let path): path
        }
    }
}
