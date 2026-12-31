import Foundation

/// What became of a move that was interrupted.
public enum RecoveryOutcome: Equatable, Sendable {
    /// It had happened. Journal and index say so now.
    case completed(JournalID)
    /// It had not happened, but the user had confirmed it. It was done again with a new entry.
    case repeated(JournalID)
    /// It had not happened. The document is `pending` and has to be processed again.
    case reprocess(DocumentID)
    /// It had not happened, or could not be repeated. The file is where it was before.
    case leftInPlace(JournalID)
    /// There is a file at both places. The document is in review.
    case bothFound(JournalID)
    /// The document or folder is at neither place. The paths are for a warning.
    case neitherFound(JournalID, source: String, target: String)
}

/// Closes the journal entries that a crash left behind. Runs at launch, before anything else.
///
/// It can be interrupted at any point and simply run again.
public struct Recovery: Sendable {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer

    public init(files: any FileStore, store: any Store, roots: Roots, filer: Filer) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
    }

    /// An entry that cannot be settled now, for example because its file has to be
    /// downloaded first, stays planned and has no outcome. Run this again later.
    ///
    /// - Throws: `FilingError.store` if library or inbox is not there, or an error of the store.
    public func run() async throws -> [RecoveryOutcome] {
        try await filer.exclusively {
            let entries = try store.plannedEntries()
            if entries.isEmpty { return [] }
            try roots.check(in: files)
            var outcomes: [RecoveryOutcome] = []
            for entry in entries {
                // One problem must not stop the others, and `planned` keeps note of it.
                if let outcome = try? await settle(entry) { outcomes.append(outcome) }
            }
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
                _ = try await filer.completeMove(entry, as: item)
            }
            return .completed(entry.id)
        case .source:
            return try await settleUnmoved(entry)
        case .both:
            let document = try await filer.documentForReview(of: entry, .bothCopiesFound)
            try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
            return .bothFound(entry.id)
        case .neither:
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
            case FilingError.folderMissing, FilingError.nameTaken:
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
        document.state = .pending
        document.reasons = []
        try store.finish(entry.id, state: .notMoved, document: document, folder: nil)
        return .reprocess(id)
    }

    // MARK: Looking

    private enum Finding { case source, target(FileEntry), both, neither }

    private func find(_ entry: JournalEntry, source: URL?, target: URL?) async throws -> Finding {
        guard let source, let original = try files.entry(at: source), try await isOriginal(original, of: entry) else {
            guard let target, let item = try files.entry(at: target), try await isMoved(item, of: entry)
            else { return .neither }
            return .target(item)
        }
        // Anything at the target counts, also another document.
        guard let target, let item = try files.entry(at: target) else { return .source }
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

    /// Also if its content was changed meanwhile.
    private func isOriginal(_ item: FileEntry, of entry: JournalEntry) async throws -> Bool {
        guard item.isDirectory == (entry.documentID == nil) else { return false }
        if item.fileID == entry.fileID { return true }
        return try await hasContent(item, of: entry)
    }

    /// A placeholder has no content to compare, so file ID and size have to do.
    private func isMoved(_ item: FileEntry, of entry: JournalEntry) async throws -> Bool {
        guard item.isDirectory == (entry.documentID == nil) else { return false }
        if entry.documentID == nil { return item.fileID == entry.fileID }
        if !item.isLocal { return item.fileID == entry.fileID && item.size == entry.size }
        // The same content can also be the file of another document.
        if item.fileID != entry.fileID, let owner = try store.document(fileID: item.fileID), owner.id != entry.documentID {
            return false
        }
        return try await hasContent(item, of: entry)
    }

    private func hasContent(_ item: FileEntry, of entry: JournalEntry) async throws -> Bool {
        guard entry.documentID != nil, item.isLocal, item.size == entry.size, item.kind != nil else { return false }
        return try await files.sha256(of: item.url) == entry.sha256
    }

    private func text(_ url: URL?, _ location: Location) -> String {
        if let url { return url.path(percentEncoded: false).precomposedStringWithCanonicalMapping }
        return switch location {
        case .inbox(let path), .folder(_, let path), .library(let path): path
        }
    }
}
