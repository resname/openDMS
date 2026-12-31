import Foundation

/// Finds files that are not where the index says, and tells whose file one is.
struct FileFinder: Sendable {
    let files: any FileStore
    let store: any Store
    let roots: Roots

    /// All files that have a location. Skips folders that cannot be read, and links.
    func allFiles(_ folders: [Folder]) throws -> [FileEntry] {
        var found: [FileEntry] = []
        var open: [URL] = []
        for item in try files.list(roots.library) + files.list(roots.inbox) {
            if item.isDirectory { open.append(item.url) } else { found.append(item) }
        }
        while let folder = open.popLast() {
            for item in (try? files.list(folder)) ?? [] {
                if item.isDirectory { open.append(item.url) } else { found.append(item) }
            }
        }
        return found.filter { roots.location(of: $0.url, folders: folders) != nil }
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
