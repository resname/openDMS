import Foundation

/// Finds files that are not where the index says, and tells whose file one is.
struct FileFinder: Sendable {
    let files: any FileStore
    let store: any Store
    let roots: Roots

    /// The file of a document: the one with its file ID, wherever it is. If that exists nowhere,
    /// the file at the indexed place, unless it belongs to another document: many apps save
    /// into a new file with a new ID, and iCloud can change the ID as well.
    ///
    /// The content may be another one than the index says.
    ///
    /// - Throws: Also if a folder cannot be read. The file with the ID could be in there, and
    ///   then the one at the indexed place would be a stranger.
    func file(of document: Document, _ folders: [Folder]) throws -> FileEntry? {
        let place = roots.url(for: document.location, folders: folders)
        let expected = try place.flatMap { try files.entry(at: $0) }
        if let expected, expected.fileID == document.fileID { return expected }
        if let own = try file(withID: document.fileID, folders) { return own }
        guard let expected, expected.kind != nil, try !belongsToAnother(expected, than: document.id, folders)
        else { return nil }
        return expected
    }

    /// `nil` only if no file in library and inbox has this ID. Throws if a folder cannot be read
    /// and the file was not found in the others.
    func file(withID id: UInt64, _ folders: [Folder]) throws -> FileEntry? {
        let (found, problem) = try search(folders)
        if let file = found.first(where: { $0.fileID == id }) { return file }
        if let problem { throw problem }
        return nil
    }

    /// All files that have a location. Skips folders that cannot be read, and links.
    func allFiles(_ folders: [Folder]) throws -> [FileEntry] { try search(folders).found }

    /// - Returns: `problem` if a folder could not be read. Hidden ones do not count, because
    ///   the system has some without access, for example the trash of a disk.
    private func search(_ folders: [Folder]) throws -> (found: [FileEntry], problem: FileStoreError?) {
        var found: [FileEntry] = []
        var problem: FileStoreError?
        var open = [roots.library, roots.inbox].map { (url: $0, isHidden: false) }
        while let folder = open.popLast() {
            do {
                for item in try files.list(folder.url) {
                    if item.isDirectory {
                        open.append((item.url, folder.isHidden || item.isHidden))
                    } else {
                        found.append(item)
                    }
                }
            } catch FileStoreError.notFound {
                continue  // It disappeared meanwhile.
            } catch let error as FileStoreError {
                if !folder.isHidden { problem = error }
            }
        }
        return (found.filter { roots.location(of: $0.url, folders: folders) != nil }, problem)
    }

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
