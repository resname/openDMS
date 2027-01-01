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

    /// The newest move of the document that was not taken back yet. `nil` as well if that was about another file,
    /// before the user chose the one that the document has now.
    public func undoableEntry(for document: DocumentID) throws -> JournalEntry? {
        var finder = UndoableEntryFinder()
        guard let entry = try store.journal(for: document).first(where: { finder.isUndoable($0) }),
              let document = try store.document(document)
        else { return nil }
        let isOfThisFile = entry.fileID == document.fileID || (entry.sha256 != nil && entry.sha256 == document.sha256)
        return entry.sequence > document.fileChosenAfter ?? 0 || isOfThisFile ? entry : nil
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

    /// Corrects the index if the file was moved by hand.
    private func followFile(of document: Document) async throws {
        let (file, location) = try await finder.currentFile(of: document, isConfirmed: false, try store.folders())
        try await filer.requireLocal(file)
        guard location != document.location else { return }
        try await finder.requireNotOfAnother(file, than: document)
        var found = document
        found.location = location
        found.fileID = file.fileID
        try store.save(found)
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
