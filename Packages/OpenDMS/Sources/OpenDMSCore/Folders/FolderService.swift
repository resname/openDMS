import Foundation

/// The folders into which documents are filed, as the user sees them in the settings.
///
/// The disk counts. Only `createStarterSet` and `add` create folders, and only `renameFolder` changes one.
/// Everything else changes the list and nothing on the disk. All of them wait for a running move,
/// because both change the same index. They throw `FilingError`, or an error of the store.
public struct FolderService: Sendable {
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

    // MARK: Adding

    /// Creates the inbox and the starter folders, as far as they do not exist, and adds the folders
    /// to the list. If this is interrupted, simply run it again.
    public func createStarterSet(_ language: StarterSet.Language) async throws {
        try await filer.exclusively {
            try requireSettledRenames()
            guard try files.entry(at: roots.library)?.isDirectory == true else { throw FileStoreError.notFound }
            guard try createFolder(at: roots.inbox) else { throw FilingError.nameTaken }
            for (name, details, subfolderPerYear) in StarterSet.folders(language)
            where try activeFolder(named: name) == nil {
                _ = try add(name, details, subfolderPerYear)
            }
        }
    }

    /// Adds a folder directly in the library. Creates it only if there is none with this name.
    ///
    /// One that the user had removed from the list is the same folder again.
    public func add(name: String, details: String, subfolderPerYear: Bool) async throws -> Folder {
        try await filer.exclusively {
            try roots.check(in: files)
            try requireSettledRenames()
            return try add(name, details, subfolderPerYear)
        }
    }

    private func add(_ name: String, _ details: String, _ subfolderPerYear: Bool) throws -> Folder {
        try requireUsable(name)
        guard let wanted = RelativePath(name) else { throw FileStoreError.other(EINVAL) }
        if try roots.isInInbox(wanted) || activeFolder(named: name) != nil { throw FilingError.nameTaken }
        guard try createFolder(at: wanted.url(in: roots.library)), let item = try finder.folder(at: wanted),
              let path = try finder.realPath(of: wanted)
        else { throw FilingError.nameTaken }

        let folders = try store.folders()
        // Renamed in Finder, and `refresh` did not notice yet.
        if folders.contains(where: { $0.isActive && $0.fileID == item.fileID }) { throw FilingError.nameTaken }
        let former = folders.first { !$0.isActive && $0.fileID == item.fileID }
            ?? folders.first { !$0.isActive && RelativePath($0.path)?.lowercased == path.lowercased }
        return try place(
            Folder(
                id: former?.id ?? FolderID(), path: path.text, fileID: item.fileID, details: details,
                subfolderPerYear: subfolderPerYear, isActive: true),
            folders)
    }

    /// - Returns: False if there is something else, for example a file or a link.
    private func createFolder(at url: URL) throws -> Bool {
        if try finder.entry(at: url) == nil {
            // Fine if somebody else was faster, for example iCloud.
            do { try files.createDirectory(url) } catch FileStoreError.nameTaken {}
        }
        return try finder.entry(at: url)?.isDirectory == true
    }

    /// `NONE` is how the model says that no folder fits.
    private func requireUsable(_ name: String) throws {
        guard !name.isEmpty, FileNamer.sanitize(name) == name, !isNoFolder(name) else { throw FileStoreError.other(EINVAL) }
    }

    private func isNoFolder(_ name: String) -> Bool { name.onOneLine.uppercased() == PromptBuilder.noFolder }

    /// Most volumes do not distinguish upper and lower case, and the model sees names on one line.
    private func activeFolder(named name: String) throws -> Folder? {
        try store.folders().first { $0.isActive && $0.path.onOneLine.lowercased() == name.onOneLine.lowercased() }
    }

    // MARK: Changing

    public func update(_ id: FolderID, details: String, subfolderPerYear: Bool) async throws {
        try await change(id) {
            $0.details = details
            $0.subfolderPerYear = subfolderPerYear
        }
    }

    /// Renames the real folder. This is in the journal and can be undone.
    public func renameFolder(_ id: FolderID, to name: String) async throws -> Folder {
        if isNoFolder(name) { throw FilingError.store(.other(EINVAL)) }
        return try await filer.renameFolder(id, to: name)
    }

    /// Takes a folder out of the list. The folder and its files stay. The app does not ask anymore
    /// where it is.
    public func deactivate(_ id: FolderID) async throws {
        try await change(id) {
            $0.isActive = false
            $0.lostPath = nil
        }
    }

    private func change(_ id: FolderID, _ change: @Sendable (inout Folder) -> Void) async throws {
        try await filer.exclusively {
            guard var folder = try store.folders().first(where: { $0.id == id }) else { throw FilingError.folderMissing(id) }
            change(&folder)
            try store.save(folder)
        }
    }

    // MARK: Places

    /// The user says where a folder is. This also puts one back into the list.
    ///
    /// - Parameter url: A folder in the library that is not in the list, not hidden, and neither the
    ///   inbox nor in it.
    public func relocate(_ id: FolderID, to url: URL) async throws -> Folder {
        try await filer.exclusively {
            try roots.check(in: files)
            try requireSettledRenames()
            let folders = try store.folders()
            guard var folder = folders.first(where: { $0.id == id }) else { throw FilingError.folderMissing(id) }
            guard let library = RelativePath(absolute: roots.library),
                  let chosen = RelativePath(absolute: url)?.rest(after: library), !chosen.names.isEmpty,
                  !chosen.names.contains(where: { $0.hasPrefix(".") }), !roots.isInInbox(chosen), !isNoFolder(chosen.text)
            else { throw FileStoreError.other(EINVAL) }
            guard let item = try finder.folder(at: chosen), let path = try finder.realPath(of: chosen)
            else { throw FilingError.folderMissing(id) }
            if item.isHidden { throw FileStoreError.other(EINVAL) }
            let isTaken = folders.contains {
                $0.id != id && $0.isActive
                    && ($0.fileID == item.fileID || RelativePath($0.path)?.lowercased == path.lowercased)
            }
            if isTaken { throw FilingError.nameTaken }
            folder.path = path.text
            folder.fileID = item.fileID
            folder.isActive = true
            folder.lostPath = nil
            return try place(folder, folders)
        }
    }

    /// Looks for folders that were renamed or moved without the app, for example in Finder, and
    /// takes over their new places. All change in one step, because two can have swapped theirs.
    ///
    /// Moves and creates nothing, and never puts a folder back into the list. Only after `Recovery`.
    ///
    /// - Returns: Folders that are nowhere in the library. The user has to say where they are, or
    ///   remove them. Nothing can be filed into them until then.
    /// - Throws: Also if a folder was not found, but the search is not complete. Then nothing changed.
    public func refresh() async throws -> [FolderID] {
        try await filer.exclusively {
            try finder.checkRoots()
            try requireSettledRenames()
            let folders = try store.folders()
            var placed = try foldersInPlace(folders), missing: [FolderID] = []
            let others = folders.filter { folder in !folder.path.isEmpty && !placed.contains { $0.id == folder.id } }
            // One that the user removed matters only if others have moved.
            if others.contains(where: \.isActive) {
                let (paths, problem) = try finder.paths(ofFoldersWithIDs: Set(others.compactMap(\.fileID)))
                for var folder in others {
                    if let path = folder.fileID.flatMap({ paths[$0] }) {
                        folder.path = path.text
                        placed.append(folder)
                    } else if folder.isActive {
                        if folder.fileID != nil, let problem { throw problem }
                        // iCloud can change the ID, and the user can create a folder again.
                        if let path = RelativePath(folder.path), let item = try finder.directory(of: folder, at: path, folders),
                           let real = try finder.realPath(of: path) {
                            folder.path = real.text
                            folder.fileID = item.fileID
                            placed.append(folder)
                        } else {
                            missing.append(folder.id)
                        }
                    }
                }
            }
            if placed.contains(where: { !folders.contains($0) }) { try save(placed, folders) }
            return try store.folders().filter { $0.lostPath != nil || missing.contains($0.id) }.map(\.id)
        }
    }

    /// Those whose own directory is exactly at their path.
    private func foldersInPlace(_ folders: [Folder]) throws -> [Folder] {
        try folders.filter { folder in
            guard let id = folder.fileID, let path = RelativePath(folder.path), let item = try finder.folder(at: path)
            else { return false }
            return try item.fileID == id && finder.realPath(of: path) == path
        }
    }

    /// Saves a folder whose place the user has chosen.
    private func place(_ folder: Folder, _ folders: [Folder]) throws -> Folder {
        // Without the others in their places, they could move along with this one.
        try save([folder] + foldersInPlace(folders.filter { $0.id != folder.id }), folders)
        return folder
    }

    /// - Parameter placed: Every folder whose place is certain, also if it did not change.
    private func save(_ placed: [Folder], _ folders: [Folder]) throws {
        let corrected = placed.compactMap { folder in
            RelativePath(folder.path).map { path in
                let old = folders.first { $0.id == folder.id }.flatMap { RelativePath($0.path) }
                return CorrectedFolder(folder: folder, wrongPath: old ?? path, path: path)
            }
        }
        let (movedAlong, displaced) = try finder.otherFolders(than: corrected, folders)
        try store.saveAll(placed + movedAlong + displaced, before: folders)
    }

    /// Throws until `Recovery` has found out whether a rename by the app has happened. Moves of
    /// documents do not matter, because they name their folder by its ID.
    private func requireSettledRenames() throws {
        let open = try store.plannedEntries() + store.entriesToCheck()
        if let rename = open.first(where: { $0.documentID == nil }) { throw FilingError.unfinished(rename.id) }
    }
}
