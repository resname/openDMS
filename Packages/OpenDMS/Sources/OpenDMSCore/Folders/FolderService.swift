import Foundation

/// What `FolderService.refresh` could not settle.
public struct FolderCheck: Equatable, Sendable {
    /// Nowhere in the library. Also those that left the list, because another folder has their place.
    /// The user has to say where they are, or remove them.
    public let missing: [FolderID]
    /// Nobody can say where they are, so they stay in the list as they were:
    /// - Not everything can be searched: a folder cannot be read or is only in iCloud.
    /// - There is a folder in the old place, but the own file ID belongs to one with another name.
    ///   The user has renamed it and made a new one, or the library was restored and has new IDs.
    /// - It was renamed by the app, and after a restart of the Mac `Recovery` could not check that yet.
    /// - It was found, but it has the place of another folder in this list.
    ///
    /// The next run can settle them, or `relocate`. If there is a folder in the old place, the app can
    /// offer exactly that one.
    public let unchecked: [FolderID]
}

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
    ///
    /// Does nothing for a name that the list already knows. So a folder that the user has removed
    /// does not come back, and one that is missing on the disk is not created again, because
    /// `refresh` reports it.
    ///
    /// - Returns: Names that could not be added, because there is something else with this name.
    public func createStarterSet(_ language: StarterSet.Language) async throws -> [String] {
        try await filer.exclusively {
            try requireNoOpenRename()
            guard try files.entry(at: roots.library)?.isDirectory == true else { throw FileStoreError.notFound }
            guard try createFolder(at: roots.inbox) else { throw FilingError.nameTaken }
            let known = try store.folders()
            var refused: [String] = []
            for (name, details, subfolderPerYear) in StarterSet.folders(language) {
                if known.contains(where: { $0.looksLike(name) || $0.lostPath?.lowercased() == name.lowercased() }) { continue }
                do {
                    _ = try add(name, details, subfolderPerYear)
                } catch FilingError.nameTaken, FilingError.unfinished {
                    refused.append(name)
                }
            }
            return refused
        }
    }

    /// Adds a folder directly in the library. Creates it only if there is none with this name.
    ///
    /// One that the user had removed from the list is the same folder again. If a folder inside is
    /// missing, it can leave the list, and `refresh` reports it.
    public func add(name: String, details: String, subfolderPerYear: Bool) async throws -> Folder {
        try await filer.exclusively {
            try roots.check(in: files)
            try requireNoOpenRename()
            return try add(name, details, subfolderPerYear)
        }
    }

    /// A new folder that the user wants for a document. One in the list with exactly this name is the same:
    /// it can be there from an attempt whose move failed. Only inside `Filer.exclusively`.
    ///
    /// - Parameter name: A `usableName`.
    func addForDocument(_ name: String) throws -> Folder {
        try store.folders().first { $0.isActive && $0.path == name } ?? add(name, "", false)
    }

    private func add(_ name: String, _ details: String, _ subfolderPerYear: Bool) throws -> Folder {
        try requireUsable(name)
        guard let wanted = RelativePath(name) else { throw FileStoreError.other(EINVAL) }
        let folders = try store.folders()
        if roots.isInInbox(wanted) || folders.contains(where: { $0.isActive && $0.looksLike(name) }) { throw FilingError.nameTaken }
        try requireChecked(wanted, folders)
        guard try createFolder(at: wanted.url(in: roots.library)), let item = try finder.folder(at: wanted),
              let path = try finder.realPath(of: wanted)
        else { throw FilingError.nameTaken }

        // Renamed in Finder, and `refresh` did not notice yet.
        if folders.contains(where: { $0.isActive && $0.fileID == item.fileID }) { throw FilingError.nameTaken }
        let former = folders.first { !$0.isActive && $0.fileID == item.fileID }
            ?? folders.first { !$0.isActive && RelativePath($0.path)?.lowercased == path.lowercased }
        let folder = Folder(
            id: former?.id ?? FolderID(), path: path.text, fileID: item.fileID, details: details,
            subfolderPerYear: subfolderPerYear, isActive: true)
        try place(folder, folders)
        return folder
    }

    /// - Returns: False if there is something else, for example a file or a link.
    private func createFolder(at url: URL) throws -> Bool {
        if try finder.entry(at: url) == nil {
            // Fine if somebody else was faster, for example iCloud.
            do { try files.createDirectory(url) } catch FileStoreError.nameTaken {}
        }
        return try finder.entry(at: url)?.isDirectory == true
    }

    /// The name that a new folder gets if the user enters this. `nil` if no folder can have it. The rules are
    /// those for the names of documents.
    public static func usableName(for text: String) -> String? {
        let name = FileNamer.sanitize(text)
        // More is not possible in one name, see `FileNamer`.
        let fits = name.decomposedStringWithCanonicalMapping.utf8.count <= 255
        return name.isEmpty || !fits || isNoFolder(name) ? nil : name
    }

    private func requireUsable(_ name: String) throws {
        guard Self.usableName(for: name) == name else { throw FileStoreError.other(EINVAL) }
    }

    /// `NONE` is how the model says that no folder fits.
    private static func isNoFolder(_ name: String) -> Bool { name.onOneLine.uppercased() == PromptBuilder.noFolder }

    // MARK: Changing

    public func update(_ id: FolderID, details: String, subfolderPerYear: Bool) async throws {
        try await change(id) {
            $0.details = details
            $0.subfolderPerYear = subfolderPerYear
        }
    }

    /// Renames the real folder. This is in the journal and can be undone.
    public func renameFolder(_ id: FolderID, to name: String) async throws -> Folder {
        if Self.isNoFolder(name) { throw FilingError.store(.other(EINVAL)) }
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

    /// The user says where a folder is. This also puts one back into the list, and settles one that
    /// `refresh` could not check, also with the same place as before.
    ///
    /// - Parameter url: A folder in the library that is not in the list, not hidden, and neither the
    ///   inbox nor in it. No folder in the list may have a name that looks the same to the model.
    /// - Returns: `lost` are folders that left the list, because the index had them in this place, but
    ///   they are nowhere in the library. `refresh` reports them as well.
    /// - Throws: `FilingError.folderNotConfirmed` with another folder that has to be settled first,
    ///   because the index has it in this place.
    public func relocate(_ id: FolderID, to url: URL) async throws -> (folder: Folder, lost: [FolderID]) {
        try await filer.exclusively {
            try roots.check(in: files)
            try requireNoOpenRename()
            let folders = try store.folders()
            guard var folder = folders.first(where: { $0.id == id }) else { throw FilingError.folderMissing(id) }
            guard let library = RelativePath(absolute: roots.library),
                  let chosen = RelativePath(absolute: url)?.rest(after: library), !chosen.names.isEmpty,
                  !chosen.names.contains(where: { $0.hasPrefix(".") }), !roots.isInInbox(chosen), !Self.isNoFolder(chosen.text)
            else { throw FileStoreError.other(EINVAL) }
            guard let item = try finder.folder(at: chosen), let path = try finder.realPath(of: chosen)
            else { throw FilingError.folderMissing(id) }
            if try finder.isHidden(chosen) { throw FileStoreError.other(EINVAL) }
            try requireChecked(path, folders.filter { $0.id != id })
            for other in folders where other.id != id && other.isActive {
                // The index still has the other one here, but this is not its directory.
                if RelativePath(other.path)?.lowercased == path.lowercased, let otherID = other.fileID, otherID != item.fileID {
                    throw FilingError.folderNotConfirmed(other.id)
                }
                if other.looksLike(path.text) { throw FilingError.nameTaken }
                // Renamed in Finder, and `refresh` did not notice yet. But if there still is a folder in
                // the place of the other one, its ID was reused. It stays unchecked until the user
                // confirms it as well.
                if other.fileID == item.fileID, try RelativePath(other.path).flatMap(finder.folder) == nil {
                    throw FilingError.nameTaken
                }
            }
            folder.path = path.text
            folder.fileID = item.fileID
            folder.isActive = true
            folder.lostPath = nil
            let lost = Set(folders.filter { $0.lostPath != nil }.map(\.id))
            try place(folder, folders)
            return (folder, try store.folders().filter { $0.lostPath != nil && !lost.contains($0.id) }.map(\.id))
        }
    }

    /// Looks for folders that were renamed or moved without the app, for example in Finder, and
    /// takes over their new places. All change in one step, because two can have swapped theirs.
    ///
    /// One folder that cannot be found does not keep the others from that. Moves and creates nothing,
    /// and never puts a folder back into the list. Only after `Recovery`.
    ///
    /// - Returns: The folders that are not settled.
    public func refresh() async throws -> FolderCheck {
        try await filer.exclusively { try refreshNow() }
    }

    /// The same. Only inside `Filer.exclusively`.
    @discardableResult
    func refreshNow() throws -> FolderCheck {
        try finder.checkRoots()
        try requireNoOpenRename()
        var before = try store.folders(), check = try findFolders()
        // One that moved along with the folder around it can be recognized in its new place.
        for _ in before where check != FolderCheck(missing: [], unchecked: []) {
            let folders = try store.folders()
            if folders == before { break }
            before = folders
            check = try findFolders()
        }
        return check
    }

    private func findFolders() throws -> FolderCheck {
        let folders = try store.folders()
        var placed = foldersInPlace(folders), missing: Set<FolderID> = []
        let inPlace = Set(placed.map(\.id)), others = folders.filter { !$0.path.isEmpty && !inPlace.contains($0.id) }
        // One that the user removed matters only if others have moved.
        guard others.contains(where: \.isActive) else { return try check(missing: [], unchecked: []) }

        let waiting = FinishedMoveCheck.UncheckedFolders(ids: try renamesToCheck().compactMap(\.folderID))
        var unchecked = Set(others.filter { waiting.contain(.library(path: $0.path), folders) }.map(\.id))
        let searched = others.filter { !unchecked.contains($0.id) }
        let (paths, problem) = try finder.paths(ofFoldersWithIDs: Set(searched.compactMap(\.fileID)))
        for var folder in searched {
            guard let path = folder.fileID.flatMap({ paths[$0] }) else { continue }
            folder.path = path.text
            placed.append(folder)
        }
        while let doubtful = placed.first(where: { isDoubtful($0, placed, folders) }) {
            placed.removeAll { $0.id == doubtful.id }
            unchecked.insert(doubtful.id)
        }
        let isSettled = { (folder: Folder) in unchecked.contains(folder.id) || placed.contains { $0.id == folder.id } }
        for folder in searched.filter({ $0.isActive && !isSettled($0) }) {
            if folder.fileID != nil, problem != nil {
                unchecked.insert(folder.id)
                continue
            }
            do {
                // iCloud can change the ID, and the user can create a folder again.
                if let known = try folderWithNewID(folder, folders) {
                    placed.append(known)
                } else if let item = try RelativePath(folder.path).flatMap(finder.folder),
                          folders.contains(where: { $0.fileID == item.fileID && unchecked.contains($0.id) }) {
                    unchecked.insert(folder.id)
                } else {
                    missing.insert(folder.id)
                }
            } catch is FileStoreError {
                unchecked.insert(folder.id)
            }
        }
        // One that the user removed never holds the others up, unless it has to wait itself.
        var inTheWay = unchecked.intersection(folders.filter(\.isActive).map(\.id))
        while let blocked = finder.folder(displacing: inTheWay, corrected(placed, folders), folders) {
            placed.removeAll { $0.id == blocked }
            unchecked.insert(blocked)
            inTheWay.insert(blocked)
        }
        if placed.contains(where: { !folders.contains($0) }) { try save(placed, folders) }
        return try check(missing: missing, unchecked: unchecked)
    }

    /// In the order of the list, with those that the app has lost before.
    private func check(missing: Set<FolderID>, unchecked: Set<FolderID>) throws -> FolderCheck {
        let folders = try store.folders()
        return FolderCheck(
            missing: folders.filter { $0.lostPath != nil || missing.contains($0.id) }.map(\.id),
            unchecked: folders.filter { $0.isActive && unchecked.contains($0.id) }.map(\.id))
    }

    /// True if a folder was found by its ID under another name, while there still is a folder in its
    /// old place. That is fine if it is the one of a folder in the list whose place is known: then
    /// they have swapped their names. Also true if the user has said that the directory is another
    /// folder, see `relocate`.
    private func isDoubtful(_ folder: Folder, _ placed: [Folder], _ folders: [Folder]) -> Bool {
        guard let listed = folders.first(where: { $0.id == folder.id }), listed.path != folder.path else { return false }
        if placed.contains(where: { $0.id != folder.id && $0.fileID == folder.fileID && $0.isActive && folders.contains($0) }) {
            return true
        }
        guard let old = RelativePath(listed.path), old.names.last != RelativePath(folder.path)?.names.last else { return false }
        do {
            guard let item = try finder.folder(at: old) else { return false }
            return !placed.contains { $0.fileID == item.fileID }
        } catch {
            return true
        }
    }

    /// The folder with the ID of the directory at its path. `nil` if that is not its own.
    private func folderWithNewID(_ folder: Folder, _ folders: [Folder]) throws -> Folder? {
        guard let path = RelativePath(folder.path), let item = try finder.directory(of: folder, at: path, folders),
              let real = try finder.realPath(of: path)
        else { return nil }
        var folder = folder
        folder.path = real.text
        folder.fileID = item.fileID
        return folder
    }

    /// Those whose own directory is exactly at their path. Without one that cannot be read.
    private func foldersInPlace(_ folders: [Folder]) -> [Folder] {
        folders.filter { folder in
            guard let id = folder.fileID, let path = RelativePath(folder.path) else { return false }
            return (try? finder.folder(at: path)?.fileID == id && finder.realPath(of: path) == path) == true
        }
    }

    /// Saves a folder whose place is certain.
    private func place(_ folder: Folder, _ folders: [Folder]) throws {
        let old = folders.first { $0.id == folder.id }.flatMap { RelativePath($0.path) }, new = RelativePath(folder.path)
        // Without the others in their places, they could leave the list or move along with this one.
        let others = folders.filter { $0.id != folder.id && RelativePath($0.path)?.lowercased != new?.lowercased }
        let inPlace = foldersInPlace(others)
        let unknown = others.filter { other in
            guard !inPlace.contains(where: { $0.id == other.id }), let path = RelativePath(other.path),
                  (try? finder.directory(of: other, at: path, folders) != nil && finder.realPath(of: path) == path) == true
            else { return false }
            // No ID says which one is right, so it stays in the folder around it.
            guard let old, let new, let rest = path.rest(after: old) else { return true }
            return (try? finder.folder(at: new.appending(rest))) == nil
        }
        let elsewhere = try finder.paths(ofFoldersWithIDs: Set(unknown.compactMap(\.fileID))).paths
        let kept = unknown.filter { other in other.fileID.flatMap { elsewhere[$0] } == nil }
        try save([folder] + inPlace + kept, folders, checked: renamesToCheck().filter { $0.folderID == folder.id }.map(\.id))
    }

    /// - Parameters:
    ///   - placed: Every folder whose place is certain, also if it did not change.
    ///   - checked: See `Store.saveAll`.
    private func save(_ placed: [Folder], _ folders: [Folder], checked: [JournalID] = []) throws {
        let (movedAlong, displaced) = try finder.otherFolders(than: corrected(placed, folders), folders)
        try store.saveAll(placed + movedAlong + displaced, before: folders, checked: checked)
    }

    private func corrected(_ placed: [Folder], _ folders: [Folder]) -> [CorrectedFolder] {
        placed.compactMap { folder in
            RelativePath(folder.path).map { path in
                let old = folders.first { $0.id == folder.id }.flatMap { RelativePath($0.path) }
                return CorrectedFolder(folder: folder, wrongPath: old ?? path, path: path)
            }
        }
    }

    // MARK: Renames by the app

    /// Throws until `Recovery` has found out whether a rename has happened. `Filer` files nothing
    /// until then either. Moves of documents do not matter, because they name their folder by its ID.
    private func requireNoOpenRename() throws {
        if let rename = try store.plannedEntries().first(where: { $0.documentID == nil }) { throw FilingError.unfinished(rename.id) }
    }

    /// After a restart of the Mac, they can be lost.
    private func renamesToCheck() throws -> [JournalEntry] { try store.entriesToCheck().filter { $0.documentID == nil } }

    /// Throws if nobody knows yet whether one of these folders has this place, or one around it.
    private func requireChecked(_ path: RelativePath, _ folders: [Folder]) throws {
        for rename in try renamesToCheck() {
            guard let folder = folders.first(where: { $0.id == rename.folderID }), let new = RelativePath(folder.path)
            else { continue }
            // A rename changes only the last name. The folder around it can have another one by now.
            let old = rename.source.lastName.map { new.parent.appending(name: $0) } ?? new
            if [old, new].contains(where: { path.lowercased.rest(after: $0.lowercased) != nil }) {
                throw FilingError.unfinished(rename.id)
            }
        }
    }
}
