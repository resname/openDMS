import Foundation

/// Takes moves back, for one document from the newest to the oldest.
public struct UndoService: Sendable {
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

    /// The newest move of the document that was not taken back yet.
    public func undoableEntry(for document: DocumentID) throws -> JournalEntry? {
        var finder = UndoableEntryFinder()
        return try store.journal(for: document).first { finder.isUndoable($0) }
    }

    /// Returns the file to the folder and name it had directly before that move, with a
    /// suffix if the name is taken. Follows folders that were renamed since. Creates a missing
    /// folder, unless it is in the list of configured ones. Finds the file if it was moved by hand, and
    /// accepts one that was edited.
    ///
    /// - Throws: `FilingError`, or an error of the store. Then the file is where it was.
    public func undo(_ id: JournalID) async throws -> Document {
        try await filer.exclusively {
            guard let documentID = try store.firstEntry(where: { $0.id == id })?.documentID,
                  let entry = try undoableEntry(for: documentID), entry.id == id,
                  let document = try store.document(documentID)
            else { throw FilingError.notUndoable }
            try roots.check(in: files)
            try await filer.requireNothingUnfinished(for: documentID)
            try await followFile(of: document)
            return try await filer.perform(documentID, to: try target(of: entry), kind: .undo, trigger: .user, undoes: id)
        }
    }

    /// Gives a folder its old name back. It stays in the folder that is around it now.
    ///
    /// - Throws: `FilingError`, or an error of the store.
    public func undoFolderRename(_ id: JournalID) async throws -> Folder {
        try await filer.exclusively {
            guard let entry = try store.firstEntry(where: { $0.id == id }), entry.documentID == nil,
                  let folderID = entry.folderID, case .library(let path) = entry.source,
                  let name = RelativePath(path)?.names.last
            else { throw FilingError.notUndoable }
            var finder = UndoableEntryFinder()
            let newest = try store.firstEntry {
                $0.documentID == nil && $0.folderID == folderID && finder.isUndoable($0)
            }
            guard newest?.id == id else { throw FilingError.notUndoable }
            return try await filer.renameFolder(folderID, to: name, kind: .undo, undoes: id)
        }
    }

    /// Where the source of the entry is now. The journal keeps the old location.
    private func target(of entry: JournalEntry) throws -> Location {
        let folders = try store.folders()
        let location = FolderRenames(try store.entries(after: entry.sequence)).currentLocation(of: entry.source, folders)
        guard let url = roots.url(for: location, folders: folders),
              let place = RelativePath(of: location, folders: folders)
        else { return location }
        // A folder on the way may be a configured one by now. One that the user took out of the
        // list and deleted is only a path, which can be created again. Others do not matter,
        // and one that cannot be read must not end this undo.
        let usable = try folders.filter { folder in
            if folder.isActive { return true }
            guard let path = RelativePath(folder.path), place.rest(after: path) != nil else { return false }
            return try finder.entry(at: path.url(in: roots.library))?.isDirectory == true
        }
        return roots.location(of: url, folders: usable) ?? location
    }

    // MARK: Files moved by hand

    /// Corrects the index if the file is somewhere else than it says.
    private func followFile(of document: Document) async throws {
        let folders = try store.folders()
        let file = try await file(of: document, folders)
        try document.requireConfirmed(file)
        guard let location = roots.location(of: file.url, folders: folders) else { throw FilingError.fileNotFound }
        try await filer.requireLocal(file)
        guard location != document.location else { return }
        var found = document
        found.location = location
        found.fileID = file.fileID
        try store.save(found)
    }

    /// By file ID, then at the indexed place, then by size and checksum among downloaded files.
    private func file(of document: Document, _ folders: [Folder]) async throws -> FileEntry {
        if let file = try finder.file(of: document, folders) {
            // In the inbox, a file with another ID is rather a new scan.
            if file.fileID == document.fileID || !document.location.isInInbox { return file }
            try document.requireConfirmed(file)
        }
        guard let sha256 = document.sha256 else { throw FilingError.fileNotFound }
        var isSearchComplete = true
        for file in try finder.allFiles(folders)
        where file.kind != nil && file.isLocal && !file.isHidden && file.size == document.size {
            do {
                guard try await files.sha256(of: file.url) == sha256 else { continue }
            } catch {
                // One that can be read later may be the document. Any other error is there to stay.
                if error as? FileStoreError == .notLocal, try !finder.belongsToAnother(file, than: document.id, folders) {
                    isSearchComplete = false
                }
                continue
            }
            if try !finder.belongsToAnother(file, than: document.id, folders) { return file }
        }
        throw isSearchComplete ? FilingError.fileNotFound : FileStoreError.notLocal
    }
}

/// Goes through journal entries from the newest to the oldest. Only moves that happened
/// count, and an undo takes the entry that it names out of the list.
private struct UndoableEntryFinder {
    private var undone: Set<JournalID> = []

    mutating func isUndoable(_ entry: JournalEntry) -> Bool {
        guard entry.state == .done else { return false }
        guard let older = entry.undoes else { return !undone.contains(entry.id) }
        undone.insert(older)
        return false
    }
}
