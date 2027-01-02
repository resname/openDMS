import Foundation

/// Finds files that are not where the index says, and tells whose file one is.
struct FileFinder: Sendable {
    let files: any FileStore
    let store: any Store
    let roots: Roots

    // MARK: Looking

    /// Like `FileStore.entry(at:)`. If a folder on the way is only in iCloud, this also asks
    /// for its download, so that `.notLocal` always means: try again later.
    func entry(at url: URL) throws -> FileEntry? {
        do {
            return try files.entry(at: url)
        } catch FileStoreError.notLocal {
            requestFolder(of: url)
            throw FileStoreError.notLocal
        }
    }

    /// Asks for the download of the folders around an item, as far as they are only in iCloud.
    func requestFolder(of url: URL) {
        var folder = url
        for _ in url.pathComponents.dropFirst() {
            folder.deleteLastPathComponent()
            // Below a folder that is not here, there is an error instead of an entry.
            if let entry = try? files.entry(at: folder), entry.isDirectory, !entry.isLocal {
                try? files.requestDownload(folder)
            }
        }
    }

    private func list(_ folder: URL) throws -> [FileEntry] {
        do {
            return try files.list(folder)
        } catch FileStoreError.notLocal {
            // If iCloud refuses, the next attempt asks again.
            try? files.requestDownload(folder)
            throw FileStoreError.notLocal
        }
    }

    /// Throws if library or inbox is not there or cannot be read. Only if this succeeds
    /// afterwards, "nothing found" says something about a document.
    func checkRoots() throws {
        try roots.check(in: files)
        for root in [roots.library, roots.inbox] { _ = try list(root) }
    }

    /// The names of an item in the folder of a place, composed. More than one means hard links.
    ///
    /// On most volumes, upper and lower case do not count, and a place finds an item that is
    /// called a little differently. The directory knows its real name.
    func names(of item: FileEntry, beside place: URL) throws -> [String] {
        try files.list(place.deletingLastPathComponent()).filter { $0.fileID == item.fileID }.map { composedName($0.url) }
    }

    func composedName(_ url: URL) -> String { url.lastPathComponent.precomposedStringWithCanonicalMapping }

    /// The document may have been edited since the entry was written. If its content is only in
    /// iCloud or cannot be read, it counts as unchanged with the same size. Otherwise the checksum
    /// is `nil`, and the next move computes it.
    ///
    /// - Returns: `modified` only if the content was read.
    func currentChecksum(of item: FileEntry, _ entry: JournalEntry) async throws -> (sha256: String?, modified: Date?) {
        let known = (item.size == entry.size ? entry.sha256 : nil, nil as Date?)
        if !item.isLocal { return known }
        let sha256: String
        do {
            sha256 = try await files.sha256(of: item.url)
        } catch let error as FileStoreError where error != .notFound && error != .notLocal {
            return known
        }
        // Size and checksum have to belong together. The next run tries again.
        guard try files.entry(at: item.url) == item else { throw FilingError.contentChanged }
        return (sha256, item.modified)
    }

    // MARK: Searching

    /// The file of a document: the one with its file ID, wherever it is. If that exists nowhere,
    /// the file at the indexed place, unless it belongs to another document: many apps save
    /// into a new file with a new ID, and iCloud can change the ID as well.
    ///
    /// The file can be where no location describes it, and its content can be another one than
    /// the index says.
    ///
    /// - Throws: Also if the search is not complete. The file with the ID could be where nobody
    ///   looked, and then the one at the indexed place would be a stranger.
    func file(of document: Document, _ folders: [Folder]) throws -> FileEntry? {
        let place = roots.url(for: document.location, folders: folders)
        let expected = try place.flatMap { try entry(at: $0) }
        if let expected, expected.fileID == document.fileID { return expected }
        if let own = try file(withID: document.fileID) { return own }
        guard let expected, expected.kind != nil, try !belongsToAnother(expected, than: document.id, folders)
        else { return nil }
        return expected
    }

    /// Where the file of a document is now, also if it was moved by hand: by file ID, then at the indexed
    /// place, then by size and checksum among downloaded files.
    ///
    /// - Parameter isConfirmed: The user decides at this moment that the file at the indexed place is the
    ///   document, whatever its ID.
    /// - Throws: `FilingError.fileNotFound` only if it is certain that it is nowhere with a location, and
    ///   `.fileNotConfirmed`, see there.
    func currentFile(
        of document: Document, isConfirmed: Bool, _ folders: [Folder]
    ) async throws -> (file: FileEntry, location: Location) {
        func result(_ file: FileEntry) throws -> (FileEntry, Location) {
            guard let location = roots.location(of: file.url, folders: folders) else { throw FilingError.fileNotFound }
            return (file, location)
        }
        if let file = try file(of: document, folders) {
            if isConfirmed { return try result(file) }
            try document.requireConfirmed(file)
            // In the inbox, a file with another ID is rather a new scan.
            if file.fileID == document.fileID || !document.location.isInInbox { return try result(file) }
        }
        guard let sha256 = document.sha256 else { throw FilingError.fileNotFound }
        var isSearchComplete = true
        for file in try allFiles(folders)
        where file.kind != nil && file.isLocal && !file.isHidden && file.size == document.size {
            do {
                guard try await files.sha256(of: file.url) == sha256 else { continue }
            } catch {
                // One that can be read later may be the document. Any other error is there to stay.
                if error as? FileStoreError == .notLocal, try !belongsToAnother(file, than: document.id, folders) {
                    isSearchComplete = false
                }
                continue
            }
            if try !belongsToAnother(file, than: document.id, folders) {
                try document.requireConfirmed(file)
                return try result(file)
            }
        }
        throw isSearchComplete ? FilingError.fileNotFound : FileStoreError.notLocal
    }

    /// `nil` only if library and inbox were searched completely, twice, and no file has this
    /// ID. Twice, because whatever moves from a folder that was not read yet into one that was
    /// is not seen the first time.
    func file(withID id: UInt64) throws -> FileEntry? {
        var completeSearches = 0
        for _ in 1...Self.maximumSearches {
            let (found, problem) = try search()
            if let file = found.first(where: { $0.item.fileID == id && !$0.item.isDirectory }) { return file.item }
            if let problem, problem != Self.changed { throw problem }
            if problem == nil { completeSearches += 1 }
            if completeSearches == 2 { return nil }
        }
        throw Self.changed
    }

    /// Where folders are below the library. One that is hidden, for example in the trash of iCloud
    /// Drive, or in the inbox counts as gone: nobody would look for filed documents there.
    ///
    /// - Returns: `problem` if one of them was not found, but there were no two complete searches.
    func paths(ofFoldersWithIDs ids: Set<UInt64>) throws -> (paths: [UInt64: RelativePath], problem: FileStoreError?) {
        guard !ids.isEmpty, let library = RelativePath(absolute: roots.library) else { return ([:], nil) }
        var last: [UInt64: RelativePath] = [:], completeSearches = 0
        for _ in 1...Self.maximumSearches {
            let (found, problem) = try search()
            var paths: [UInt64: RelativePath] = [:]
            for (item, isHidden) in found where item.isDirectory && !isHidden && ids.contains(item.fileID) {
                guard let path = RelativePath(absolute: item.url)?.rest(after: library), !roots.isInInbox(path) else { continue }
                paths[item.fileID] = path
            }
            if paths.count == ids.count { return (paths, nil) }
            if let problem, problem != Self.changed { return (paths, problem) }
            // If only an earlier search has found one, something moves at this moment.
            if problem == nil, Set(last.keys).isSubset(of: paths.keys) { completeSearches += 1 }
            if completeSearches == 2 { return (paths, nil) }
            last = paths
        }
        return (last, Self.changed)
    }

    /// True if nobody would look for the file where it is: in the trash, or in a folder inside the inbox,
    /// where the app does not look and which is not the library either. Review, inbox and comparison all
    /// have to use this, so that a document is not missing for one and filed for the other.
    func isHidden(_ file: FileEntry) -> Bool {
        guard let path = RelativePath(absolute: file.url), !file.isHidden else { return file.isHidden }
        if let library = RelativePath(absolute: roots.library), let path = path.rest(after: library) {
            return path.names.contains { $0.hasPrefix(".") } || roots.isInInbox(path.parent.parent)
        }
        return RelativePath(absolute: roots.inbox).flatMap { path.rest(after: $0) }.map { $0.names.count > 1 } ?? false
    }

    /// All files that have a location, without links. Throws if the search is not complete.
    func allFiles(_ folders: [Folder]) throws -> [FileEntry] {
        let (found, problem) = try search()
        if let problem { throw problem }
        return found.map(\.item).filter { !$0.isDirectory && roots.location(of: $0.url, folders: folders) != nil }
    }

    /// A folder disappeared during the search. It may be somewhere else now.
    static let changed = FileStoreError.other(EAGAIN)
    /// If something changes all the time, the next attempt has to find out.
    static let maximumSearches = 4

    /// Everything below library and inbox, also files that no location describes.
    ///
    /// - Parameter willRead: Called before each folder, and ends the search if it throws.
    /// - Returns: `isHidden` is also true inside a hidden folder. `problem` if a folder could not be
    ///   read. One that no download and no second search can solve comes first. Hidden folders do not
    ///   count, because the system has some without access, for example the trash of a disk.
    /// - Throws: If library or inbox itself cannot be read.
    func search(willRead: () throws -> Void = {}) throws -> (found: [(item: FileEntry, isHidden: Bool)], problem: FileStoreError?) {
        var found: [(item: FileEntry, isHidden: Bool)] = []
        var problems: [FileStoreError] = []
        var open: [(url: URL, isHidden: Bool)] = []
        func read(_ folder: URL, isHidden: Bool) throws {
            // Nobody misses what is in a hidden folder, so that is no reason to load it.
            for item in try isHidden ? files.list(folder) : list(folder) {
                found.append((item, isHidden || item.isHidden))
                if item.isDirectory { open.append((item.url, isHidden || item.isHidden)) }
            }
        }
        for root in [roots.library, roots.inbox] { try read(root, isHidden: false) }
        while let folder = open.popLast() {
            try willRead()
            do {
                try read(folder.url, isHidden: folder.isHidden)
            } catch let error as FileStoreError {
                if !folder.isHidden { problems.append(error == .notFound ? Self.changed : error) }
            }
        }
        let lasting = problems.first { $0 != Self.changed && $0 != .notLocal }
        return (found, lasting ?? problems.first { $0 == Self.changed } ?? problems.first)
    }

    // MARK: Owners

    /// True if another document has this file ID, or lies at this place according to the index.
    /// A missing document has no place.
    func belongsToAnother(_ file: FileEntry, than id: DocumentID?, _ folders: [Folder]) throws -> Bool {
        if let owner = try store.document(fileID: file.fileID), owner.id != id { return true }
        let path = RelativePath(absolute: file.url)
        return try store.documents(in: Set(DocumentState.allCases).subtracting([.missing])).contains { other in
            other.id != id
                && roots.url(for: other.location, folders: folders).flatMap(RelativePath.init(absolute:)) == path
        }
    }

    /// True if the content of this file is the one of another document. False if it cannot be read.
    func hasContentOfAnother(_ file: FileEntry, than document: Document) async throws -> Bool {
        guard file.isLocal, let sha256 = try? await files.sha256(of: file.url), sha256 != document.sha256 else { return false }
        return try store.documents(sha256: sha256).contains { $0.id != document.id }
    }

    /// Has to be asked before the index or the journal takes a file for a document that has another ID.
    /// The ID alone cannot say whose file it is: iCloud or a backup can have given new ones to two files,
    /// and the user can have exchanged their names.
    ///
    /// - Parameter sha256: Of the file.
    /// - Throws: `FilingError.fileOfAnotherDocument`. Never if this document has the same content itself.
    func requireNotOfAnother(_ file: FileEntry, _ sha256: String, than document: Document) throws {
        guard file.fileID != document.fileID, sha256 != document.sha256,
              try store.documents(sha256: sha256).contains(where: { $0.id != document.id })
        else { return }
        throw FilingError.fileOfAnotherDocument
    }

    /// The same for a file whose content was not read yet.
    func requireNotOfAnother(_ file: FileEntry, than document: Document) async throws {
        guard file.fileID != document.fileID else { return }
        let sha256 = try await files.sha256(of: file.url)
        guard try entry(at: file.url) == file else { throw FilingError.contentChanged }
        try requireNotOfAnother(file, sha256, than: document)
    }

    // MARK: Folders of the list

    /// `nil` if there is no folder. Follows no link on the way, because it could lead out of
    /// the library.
    func folder(at path: RelativePath) throws -> FileEntry? {
        var item: FileEntry?
        for count in 1...max(path.names.count, 1) {
            item = try entry(at: path.prefix(count).url(in: roots.library))
            guard item?.isDirectory == true else { return nil }
        }
        return item
    }

    /// `nil` also if the index has a wrong path, and another folder of the list is there. One with an
    /// unknown ID can still be another one, if the folder itself is somewhere else.
    func directory(of folder: Folder, at path: RelativePath, _ folders: [Folder]) throws -> FileEntry? {
        guard let item = try self.folder(at: path) else { return nil }
        // An unknown ID says nothing, because iCloud can change it. The one of another folder does.
        // Only a folder without an ID can be one that was taken out of the list and added again.
        let isOther = folder.fileID != item.fileID && folders.contains {
            $0.id != folder.id && $0.fileID == item.fileID && ($0.isActive || folder.fileID != nil)
        }
        return isOther ? nil : item
    }

    /// A path with the names that its folders really have, because on most volumes it finds them also
    /// if upper and lower case differ. `nil` if there is no folder.
    func realPath(of path: RelativePath) throws -> RelativePath? {
        var real = path.prefix(0)
        for name in path.names {
            let place = real.appending(name: name)
            guard let item = try folder(at: place),
                  let name = try names(of: item, beside: place.url(in: roots.library)).first
            else { return nil }
            real = real.appending(name: name)
        }
        return real
    }

    /// True if the folder or one around it is invisible in Finder.
    func isHidden(_ path: RelativePath) throws -> Bool {
        try (1...max(path.names.count, 1)).contains { try entry(at: path.prefix($0).url(in: roots.library))?.isHidden == true }
    }

    /// A folder that is not corrected, with the path where it would be.
    private typealias Other = (folder: Folder, path: RelativePath, outer: CorrectedFolder?)

    /// - Returns: `outer` is the corrected folder that takes the other one along.
    private func others(than corrected: [CorrectedFolder], _ folders: [Folder]) -> [Other] {
        folders.compactMap { folder in
            guard !corrected.contains(where: { $0.folder.id == folder.id }), let path = RelativePath(folder.path)
            else { return nil }
            let outer = corrected.filter { path.rest(after: $0.wrongPath) != nil }
                .max { $0.wrongPath.names.count < $1.wrongPath.names.count }
            guard let outer, let rest = path.rest(after: outer.wrongPath) else { return (folder, path, nil) }
            return (folder, outer.path.appending(rest), outer)
        }
    }

    /// The corrected folder that would be at or closest around the place of another one.
    private func closest(to other: Other, _ corrected: [CorrectedFolder]) -> CorrectedFolder? {
        corrected.filter { other.path.lowercased.rest(after: $0.path.lowercased) != nil }
            .max { $0.path.names.count < $1.path.names.count }
    }

    /// A corrected folder that cannot be saved, because it would displace one of these. `nil` if
    /// there is none. Moving along with the folder around it displaces nobody.
    func folder(displacing ids: Set<FolderID>, _ corrected: [CorrectedFolder], _ folders: [Folder]) -> FolderID? {
        for other in others(than: corrected, folders) where ids.contains(other.folder.id) {
            let closest = closest(to: other, corrected)
            if closest?.path.lowercased == other.outer?.path.lowercased { continue }
            // One of the two is not where the index has it.
            if let closest, closest.wrongPath != closest.path { return closest.folder.id }
            return other.outer?.folder.id
        }
        return nil
    }

    /// What becomes of the other folders when some get their real paths. The disk shows whose
    /// directory is at a path. Folders inside a corrected one move along. Others that the index has
    /// at or inside a path that belongs to a corrected folder get the path at which their own
    /// directory is. Without one, they leave the list and have no path, because two folders with one
    /// path would mix up their documents.
    ///
    /// - Throws: `FilingError.folderNotConfirmed` with a folder in the list that is not at its path
    ///   anymore, but cannot be looked for everywhere.
    func otherFolders(
        than corrected: [CorrectedFolder], _ folders: [Folder]
    ) throws -> (movedAlong: [Folder], displaced: [Folder]) {
        var certain = corrected.map { (fileID: $0.folder.fileID, path: $0.path) }, displaced: [Folder] = []
        var others = others(than: corrected, folders)
        func isDisplaced(_ other: Other) -> Bool {
            let path = other.path.lowercased, outer = other.outer?.path.lowercased
            return closest(to: other, corrected)?.path.lowercased != outer
                || (path != outer && certain.contains { $0.path.lowercased == path })
        }
        while let index = others.firstIndex(where: isDisplaced) {
            var folder = others.remove(at: index).folder
            var path: RelativePath?
            if let id = folder.fileID {
                let (paths, problem) = try paths(ofFoldersWithIDs: [id])
                path = paths[id]
                // One that the user removed never holds the others up.
                if path == nil, problem != nil, folder.isActive { throw FilingError.folderNotConfirmed(folder.id) }
            }
            // The same directory can be in the list twice.
            if let path, !certain.contains(where: { $0.path == path && $0.fileID != folder.fileID }) {
                folder.path = path.text
                certain.append((folder.fileID, path))
            } else {
                if folder.isActive { folder.lostPath = folder.path }
                folder.path = ""
                folder.isActive = false
            }
            displaced.append(folder)
        }
        let movedAlong = others.filter { $0.path.text != $0.folder.path }.map { other in
            var folder = other.folder
            folder.path = other.path.text
            return folder
        }
        return (movedAlong, displaced)
    }
}

/// A folder whose real place is known.
struct CorrectedFolder {
    /// With the path and the file ID that it really has.
    let folder: Folder
    /// `wrongPath` is the one in the index. Both are the same if that is right.
    let wrongPath, path: RelativePath
}
