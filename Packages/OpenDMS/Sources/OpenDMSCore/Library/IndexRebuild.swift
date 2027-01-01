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
    /// What `compare` has found before anything was added.
    public internal(set) var comparison = ComparisonReport()
    /// What the user has to know about the new database, see `Store.replacement`. Call
    /// `confirmReplacement` after they have read it.
    public internal(set) var replacement: DatabaseReplacement?

    /// Whether the moves from before the replacement are known. If not, none of them can be undone.
    /// Says only what the user has not read yet, so it is true again after `confirmReplacement`.
    public var hasUndoHistory: Bool { !isHistoryLost }
    /// Whether it is known what the user had confirmed before the replacement. If not, the app files
    /// nothing alone until enough documents are confirmed again. True again like `hasUndoHistory`.
    public var hasConfirmedFilings: Bool { !isHistoryLost }
    private var isHistoryLost: Bool { replacement.map { $0.cause != .damagedSearchIndex } ?? false }
}

/// One run of `Librarian.rebuildIndex`.
struct IndexRebuild {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let texts: TextReading
    private let finder: FileFinder
    private var report: RebuildReport
    /// File IDs of files whose content is only in iCloud.
    private var placeholders: Set<UInt64> = []

    /// How long it takes to read a text, compared with adding a name.
    private static let workOfText = 50.0

    /// - Parameter comparison: Made just before. Otherwise a file that was moved could get a second document.
    init(
        files: any FileStore, store: any Store, roots: Roots, filer: Filer, texts: TextReading, comparison: ComparisonReport
    ) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.texts = texts
        report = RebuildReport(comparison: comparison)
        finder = FileFinder(files: files, store: store, roots: roots)
    }

    mutating func run(progress: @Sendable (Double) -> Void) async throws -> RebuildReport {
        try finder.checkRoots()
        // All names first: after an interruption, every document can at least be found by its name.
        let found = try newFiles()
        let expected = try found.count { $0.item.isLocal } + readable(store.documentsWithoutText(after: nil, limit: .max)).count
        let work = Double(found.count) + Self.workOfText * Double(expected)
        for (index, file) in found.enumerated() {
            try Task.checkCancellation()
            if try await add(file) { report.added += 1 }
            progress(Double(index + 1) / work)
        }
        let unread = try store.documentsWithoutText(after: nil, limit: .max), count = readable(unread).count
        // Without any work, a document can still have come from the inbox meanwhile.
        let names = work == 0 ? 0 : Double(found.count) / work
        var done = 0
        for document in unread {
            try Task.checkCancellation()
            if try await !texts.read(document) { report.withoutText += 1 }
            guard !placeholders.contains(document.fileID) else { continue }
            done += 1
            progress(names + (1 - names) * Double(done) / Double(count))
        }
        // Without folders, there was nothing to go through.
        if report.isComplete, report.unsettledFolders.isEmpty, try store.folders().contains(where: \.isActive) {
            try store.finishRebuild()
        }
        report.replacement = try store.replacement()
        progress(1)
        return report
    }

    /// The others take no time.
    private func readable(_ documents: [Document]) -> [Document] { documents.filter { !placeholders.contains($0.fileID) } }

    // MARK: Names

    private typealias NewFile = (item: FileEntry, location: Location)

    /// Supported files in the folders of the list that belong to no document.
    private mutating func newFiles() throws -> [NewFile] {
        var (found, problem) = try search()
        for _ in 1..<FileFinder.maximumSearches where problem == FileFinder.changed { (found, problem) = try search() }
        report.isComplete = problem == nil
        placeholders = Set(found.filter { !$0.item.isLocal }.map(\.item.fileID))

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
            try store.save(Document(found: file.item, name: finder.composedName(file.item.url), at: file.location, in: folder))
            return true
        }
    }
}

extension Document {
    /// A file in a folder of the list that no document has. Its text and its checksum are read later.
    init(found file: FileEntry, name: String, at location: Location, in folder: FolderID) {
        self.init(
            id: DocumentID(), state: .filed, location: location, originalName: name, fileID: file.fileID, size: file.size,
            sha256: nil, reasons: [], metadata: Self.metadata(from: name), folderID: folder,
            // The best guess: a move keeps this date, and documents are filed soon after the scan.
            receivedAt: file.modified, filedAt: file.modified)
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
}
