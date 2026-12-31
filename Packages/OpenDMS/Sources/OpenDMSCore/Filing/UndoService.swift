import Foundation

/// Takes moves back, for one document from the newest to the oldest.
public struct UndoService: Sendable {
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

    /// The newest move of the document that was not taken back yet.
    public func undoableEntry(for document: DocumentID) throws -> JournalEntry? {
        var finder = UndoableEntryFinder()
        return try store.journal(for: document).first { finder.isUndoable($0) }
    }

    /// Returns the file to the folder and name it had directly before that move, with a
    /// suffix if the name is taken. Finds the file if it was moved by hand.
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
            return try await filer.perform(documentID, to: entry.source, kind: .undo, trigger: .user, undoes: id)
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

    // MARK: Files moved by hand

    /// Corrects the index if the file is somewhere else than it says.
    private func followFile(of document: Document) async throws {
        let folders = try store.folders()
        let file = try await file(of: document, folders)
        guard let location = roots.location(of: file.url, folders: folders) else { throw FilingError.fileNotFound }
        try await filer.requireLocal(file)
        guard location != document.location || file.fileID != document.fileID else { return }
        var found = document
        found.location = location
        found.fileID = file.fileID
        try store.save(found)
    }

    /// By file ID, then by size and checksum among downloaded files.
    private func file(of document: Document, _ folders: [Folder]) async throws -> FileEntry {
        let expected = try roots.url(for: document.location, folders: folders).flatMap { try files.entry(at: $0) }
        if let expected, expected.fileID == document.fileID { return expected }
        let all = try allFiles().filter { roots.location(of: $0.url, folders: folders) != nil }
        if let file = all.first(where: { $0.fileID == document.fileID }) { return file }

        guard let sha256 = document.sha256 else { throw FilingError.fileNotFound }
        // Files of other documents with the same content are not this one.
        let others = try store.documents(sha256: sha256).filter { $0.id != document.id }
        let takenPaths = others.compactMap {
            roots.url(for: $0.location, folders: folders).flatMap(RelativePath.init(absolute:))
        }
        func isTaken(_ file: FileEntry) -> Bool {
            others.contains { $0.fileID == file.fileID } || takenPaths.contains { $0 == RelativePath(absolute: file.url) }
        }
        for file in [expected].compactMap({ $0 }) + all
        where file.kind != nil && file.isLocal && !file.isHidden && file.size == document.size && !isTaken(file) {
            // A file that cannot be read now is not found.
            if (try? await files.sha256(of: file.url)) == sha256 { return file }
        }
        throw FilingError.fileNotFound
    }

    /// All files in library and inbox. Skips folders that cannot be read, and links.
    private func allFiles() throws -> [FileEntry] {
        var found: [FileEntry] = []
        var folders: [URL] = []
        for item in try files.list(roots.library) + files.list(roots.inbox) {
            if item.isDirectory { folders.append(item.url) } else { found.append(item) }
        }
        while let folder = folders.popLast() {
            for item in (try? files.list(folder)) ?? [] {
                if item.isDirectory { folders.append(item.url) } else { found.append(item) }
            }
        }
        return found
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
