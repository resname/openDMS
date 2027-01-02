import Foundation

/// What one call of `Librarian.readTexts` has done.
public struct TextPortion: Equatable, Sendable {
    public internal(set) var read = 0
    /// The content is only in iCloud or could not be read. Another run tries it again.
    public internal(set) var unread = 0
    /// Where the next portion begins. `nil` if nothing was left.
    public internal(set) var last: DocumentID?
}

/// Reads texts for the search from files that are on the Mac. Changes no metadata and asks no model.
struct TextReading {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let recognizer: any TextRecognizer
    private let finder: FileFinder
    /// The file that is being parsed now.
    private let opened: Locked<FileEntry?>

    init(files: any FileStore, store: any Store, roots: Roots, filer: Filer, recognizer: any TextRecognizer, opened: Locked<FileEntry?>) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.recognizer = recognizer
        self.opened = opened
        finder = FileFinder(files: files, store: store, roots: roots)
    }

    func readPortion(after last: DocumentID?, atMost count: Int) async throws -> TextPortion {
        try finder.checkRoots()
        var portion = TextPortion()
        for document in try store.documentsWithoutText(after: last, limit: count) {
            try Task.checkCancellation()
            if try await read(document) { portion.read += 1 } else { portion.unread += 1 }
            portion.last = document.id
        }
        return portion
    }

    /// Also learns the checksum and the date of the last change.
    ///
    /// - Returns: False if the file cannot be read now.
    func read(_ document: Document) async throws -> Bool {
        guard let url = roots.url(for: document.location, folders: try store.folders()) else { return false }
        let item: FileEntry, sha256: String, pages: [PageText]
        do {
            guard let entry = try files.entry(at: url), entry.fileID == document.fileID, entry.isLocal, entry.kind != nil
            else { return false }
            item = entry
            // One that crashes the parser must not end the app at every start, see `CarefulProbe`.
            guard try store.openings(of: item) < CarefulProbe.maximumAttempts else { return false }
            sha256 = try await files.sha256(of: url)
            _ = try store.countOpening(of: item)
            opened.withLock { $0 = item }
            defer {
                opened.withLock { $0 = nil }
                try? store.forgetOpenings(of: item)
            }
            // Whoever ends the app cancels this first and then looks whether something is open.
            try Task.checkCancellation()
            pages = try await recognizer.recognize(url)
            // Otherwise the text could be the one of another file.
            guard try files.entry(at: url) == item else { return false }
        } catch is TextRecognitionError {
            try Task.checkCancellation()
            return false
        } catch is FileStoreError {
            try Task.checkCancellation()
            try finder.checkRoots()
            return false
        }
        return try await filer.exclusively {
            // This can have waited for a comparison or a move that has found a newer content.
            guard var current = try store.document(document.id), current.fileID == item.fileID,
                  current.sha256 == document.sha256, current.size == document.size
            else { return false }
            (current.sha256, current.size, current.modified) = (sha256, item.size, item.modified)
            try store.save(current)
            try store.saveText(pages, for: document.id)
            return true
        }
    }
}
