import Foundation

/// What `Librarian.rebuildIndex` has done, and what the new index cannot know.
public struct RebuildReport: Equatable, Sendable {
    /// Files that are documents in the index now, and were not before.
    public internal(set) var added = 0
    /// Documents that can only be found by their name, because the content is only in iCloud or could
    /// not be read. Another run tries it again.
    public internal(set) var withoutText = 0
    /// Folders of the list whose files were not added, because nobody can say where the folders are.
    /// The user has to settle them, see `FolderService.relocate`. After that, another run adds the files.
    public internal(set) var unsettledFolders: [FolderID] = []
    /// False if a folder could not be read. Another run adds what is in it.
    public internal(set) var isComplete = true
    /// Whether the index knows earlier moves. It does not if it is new, and then none of them can be
    /// undone: tell the user.
    public internal(set) var hasUndoHistory = false
    /// Whether the index knows what the user has confirmed. It does not if it is new, and then the app
    /// files nothing alone until enough documents are confirmed again: tell the user.
    public internal(set) var hasConfirmedFilings = false
}

/// One run of `Librarian.rebuildIndex`.
struct IndexRebuild {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let recognizer: any TextRecognizer
    private let finder: FileFinder
    private var report = RebuildReport()

    /// Names are added in a moment, compared with reading.
    private static let shareOfNames = 0.1

    init(files: any FileStore, store: any Store, roots: Roots, filer: Filer, recognizer: any TextRecognizer) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.recognizer = recognizer
        finder = FileFinder(files: files, store: store, roots: roots)
    }

    mutating func run(progress: @Sendable (Double) -> Void) async throws -> RebuildReport {
        try finder.checkRoots()
        progress(0)
        // All names first: after an interruption, every document can at least be found by its name.
        let found = try newFiles()
        for (index, file) in found.enumerated() {
            try Task.checkCancellation()
            if try await add(file) { report.added += 1 }
            progress(Self.shareOfNames * Double(index + 1) / Double(found.count))
        }
        let unread = try store.documents(in: [.filed, .review]).filter { try !$0.location.isInInbox && store.text(of: $0.id).isEmpty }
        for (index, document) in unread.enumerated() {
            try Task.checkCancellation()
            if try await !read(document) { report.withoutText += 1 }
            progress(Self.shareOfNames + (1 - Self.shareOfNames) * Double(index + 1) / Double(unread.count))
        }
        report.hasUndoHistory = try !store.journal(before: nil, limit: 1).isEmpty
        report.hasConfirmedFilings = try !store.confirmedFilings().isEmpty
        progress(1)
        return report
    }

    // MARK: Names

    private typealias NewFile = (item: FileEntry, location: Location)

    /// Supported files in the folders of the list that belong to no document.
    private mutating func newFiles() throws -> [NewFile] {
        var (found, problem) = try search()
        for _ in 1..<FileFinder.maximumSearches where problem == FileFinder.changed { (found, problem) = try search() }
        report.isComplete = problem == nil

        let folders = try store.folders(), library = RelativePath(absolute: roots.library)
        func path(_ item: FileEntry) -> RelativePath? { library.flatMap { RelativePath(absolute: item.url)?.rest(after: $0) } }
        var directories: [String: UInt64] = [:]
        for (item, isHidden) in found where item.isDirectory && !isHidden {
            if let path = path(item) { directories[path.text] = item.fileID }
        }
        let listed = folders.filter(\.isActive)
        let settled = Set(listed.filter { folder in
            directories[folder.path].map { folder.fileID == nil || folder.fileID == $0 } == true
        }.map(\.id))
        report.unsettledFolders = folders.filter { ($0.isActive || $0.lostPath != nil) && !settled.contains($0.id) }.map(\.id)

        let documents = try store.documents(in: Set(DocumentState.allCases)), knownIDs = Set(documents.map(\.fileID))
        let knownPlaces = Set(documents.filter { $0.state != .missing }.compactMap { RelativePath(of: $0.location, folders: folders)?.text })
        return found.compactMap { item, isHidden -> NewFile? in
            guard !item.isDirectory, !isHidden, item.kind != nil, !knownIDs.contains(item.fileID), let path = path(item),
                  !roots.isInInbox(path), !knownPlaces.contains(path.text),
                  let location = roots.location(of: item.url, folders: listed), case .folder(let id, _) = location, settled.contains(id)
            else { return nil }
            return (item, location)
        }.sorted { $0.item.url.path < $1.item.url.path }
    }

    private func search() throws -> (found: [(item: FileEntry, isHidden: Bool)], problem: FileStoreError?) {
        try finder.search { try Task.checkCancellation() }
    }

    /// - Returns: False if the file is somewhere else by now, or already has a document.
    private func add(_ file: NewFile) async throws -> Bool {
        try await filer.exclusively {
            guard case .folder(let folder, _) = file.location, try files.entry(at: file.item.url) == file.item,
                  try store.document(fileID: file.item.fileID) == nil,
                  let url = roots.url(for: file.location, folders: try store.folders()),
                  RelativePath(absolute: url) == RelativePath(absolute: file.item.url)
            else { return false }
            let name = finder.composedName(file.item.url)
            try store.save(Document(
                id: DocumentID(), state: .filed, location: file.location, originalName: name, fileID: file.item.fileID,
                size: file.item.size, sha256: nil, reasons: [], metadata: Self.metadata(from: name), folderID: folder,
                // The best guess: a move keeps this date, and documents are filed soon after the scan.
                receivedAt: file.item.modified, filedAt: file.item.modified))
            return true
        }
    }

    private static func metadata(from name: String) -> DocumentMetadata {
        let parts = FileNamer.parse(name)
        let whole = (name as NSString).deletingPathExtension
        guard let parts, !parts.title.isEmpty else {
            return DocumentMetadata(documentType: "", sender: nil, date: nil, referenceYear: nil, title: whole, tags: [])
        }
        return DocumentMetadata(
            documentType: "", sender: parts.sender.isEmpty ? nil : parts.sender, date: parts.date, referenceYear: nil,
            title: parts.title, tags: [])
    }

    // MARK: Text

    /// Reads the text and the checksum of a file that is on the Mac.
    private func read(_ document: Document) async throws -> Bool {
        guard let url = roots.url(for: document.location, folders: try store.folders()) else { return false }
        let item: FileEntry, sha256: String, pages: [PageText]
        do {
            guard let entry = try files.entry(at: url), entry.fileID == document.fileID, entry.isLocal, entry.kind != nil
            else { return false }
            item = entry
            sha256 = try await files.sha256(of: url)
            pages = try await recognizer.recognize(url)
            // Otherwise the text could be the one of another file.
            guard try files.entry(at: url) == item else { return false }
        } catch is TextRecognitionError {
            return false
        } catch is FileStoreError {
            try Task.checkCancellation()
            try finder.checkRoots()
            return false
        }
        return try await filer.exclusively {
            guard var current = try store.document(document.id), current.fileID == item.fileID else { return false }
            if current.sha256 == nil || current.size != item.size {
                current.sha256 = sha256
                current.size = item.size
                try store.save(current)
            }
            try store.saveText(pages, for: document.id)
            return true
        }
    }
}
