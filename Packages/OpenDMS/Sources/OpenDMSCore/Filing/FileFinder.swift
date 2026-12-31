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
    /// iCloud or cannot be read, it counts as unchanged with the same size. Otherwise this is
    /// `nil`, and the next move computes it.
    func currentChecksum(of item: FileEntry, _ entry: JournalEntry) async throws -> String? {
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

    /// `nil` only if library and inbox were searched completely, twice, and no file has this
    /// ID. Twice, because whatever moves from a folder that was not read yet into one that was
    /// is not seen the first time.
    func file(withID id: UInt64) throws -> FileEntry? { try item(withID: id, isDirectory: false) }

    /// Below the library. As for files, `nil` only after a complete search.
    func path(ofFolderWithID id: UInt64) throws -> RelativePath? {
        guard let library = RelativePath(absolute: roots.library) else { return nil }
        return try item(withID: id, isDirectory: true).flatMap { RelativePath(absolute: $0.url)?.rest(after: library) }
    }

    private func item(withID id: UInt64, isDirectory: Bool) throws -> FileEntry? {
        for isLast in [false, true] {
            let (found, problem) = try search()
            if let file = found.first(where: { $0.fileID == id && $0.isDirectory == isDirectory }) { return file }
            if let problem, isLast || problem != Self.changed { throw problem }
        }
        return nil
    }

    /// All files that have a location, without links. Throws if the search is not complete.
    func allFiles(_ folders: [Folder]) throws -> [FileEntry] {
        let (found, problem) = try search()
        if let problem { throw problem }
        return found.filter { !$0.isDirectory && roots.location(of: $0.url, folders: folders) != nil }
    }

    /// A folder disappeared during the search. It may be somewhere else now.
    private static let changed = FileStoreError.other(EAGAIN)

    /// Everything below library and inbox, also files that no location describes.
    ///
    /// - Returns: `problem` if a folder could not be read. One that no download and no second
    ///   search can solve comes first. Hidden folders do not count, because the system has some
    ///   without access, for example the trash of a disk.
    /// - Throws: If library or inbox itself cannot be read.
    private func search() throws -> (found: [FileEntry], problem: FileStoreError?) {
        var found: [FileEntry] = []
        var problems: [FileStoreError] = []
        var open: [(url: URL, isHidden: Bool)] = []
        func read(_ folder: URL, isHidden: Bool) throws {
            for item in try list(folder) {
                found.append(item)
                if item.isDirectory { open.append((item.url, isHidden || item.isHidden)) }
            }
        }
        for root in [roots.library, roots.inbox] { try read(root, isHidden: false) }
        while let folder = open.popLast() {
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
}
