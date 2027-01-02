import Foundation

public enum FilingError: Error, Equatable {
    /// A file in the inbox is not the one that was read, or a file changes at this moment.
    /// Process it again. Also if the app wanted to file a document alone that does not wait for that
    /// anymore.
    case contentChanged
    case sourceMissing, folderMissing(FolderID), nameTaken, notUndoable, fileNotFound, store(FileStoreError)
    /// An earlier move was interrupted, and `Recovery` has to close its journal entry first.
    /// Another move on top could make it impossible to tell what happened.
    case unfinished(JournalID)
    /// The document has `ReviewReason.fileReplaced`, and only the user can say that this file is
    /// the document: by filing or correcting it. Nothing was changed.
    case fileNotConfirmed
    /// The file at the place of this document has another file ID and the content of another document:
    /// the two have changed places, or one was copied over the other. Nothing was changed.
    /// `Librarian.compare` finds the file of each document again. After that, the user can repeat it.
    case fileOfAnotherDocument
    /// There is a folder at the place of this one, but with another file ID. The own one is
    /// somewhere else, or the library cannot be searched completely. Also if this folder is in the
    /// way of another one and cannot be looked for. Only the user can say where it is: with
    /// `FolderService.relocate`, also to the same place. Nothing was changed.
    case folderNotConfirmed(FolderID)
}

/// Moments at which a crash test ends the process.
public enum FaultPoint: CaseIterable, Sendable { case afterPlanned, afterRetarget, afterMove, beforeDone }

/// Moves documents and renames folders. Every move is in the journal before it happens.
///
/// If something throws, the file is where it was, or its entry is still `planned` and
/// `Recovery` finds out. There must be only one `Filer` for a library, because it does one
/// operation at a time, and that is what keeps a folder rename from slipping under a move.
public actor Filer {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let finder: FileFinder
    private let clock: @Sendable () -> Date
    private let fault: @Sendable (FaultPoint) -> Void

    /// The move that happens at this moment. It can wait without a limit for another app that keeps the
    /// file, and everything else that moves something waits with it.
    public private(set) var runningMove: JournalEntry?
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// For tests.
    var numberWaiting: Int { waiting.count }

    /// - Parameter fault: Called at every `FaultPoint`. Only for tests.
    public init(
        files: any FileStore, store: any Store, roots: Roots, clock: @escaping @Sendable () -> Date,
        fault: @escaping @Sendable (FaultPoint) -> Void = { _ in }
    ) {
        self.files = files
        self.store = store
        self.roots = roots
        finder = FileFinder(files: files, store: store, roots: roots)
        self.clock = clock
        self.fault = fault
    }

    /// Files or corrects a document.
    ///
    /// - Parameters:
    ///   - subfolder: One name. Created if it is missing.
    ///   - name: One name. Gets a suffix if it is taken.
    ///   - kind: `filing` or `correction`.
    ///   - trigger: With `automatic`, only a `pending` document in the inbox is moved.
    /// - Throws: `FilingError`, or an error of the store.
    public func move(
        _ id: DocumentID, to folder: FolderID, subfolder: String?, name: String,
        kind: JournalEntry.Kind, trigger: JournalEntry.Trigger
    ) async throws -> Document {
        guard kind == .filing || kind == .correction else { throw FilingError.store(.other(EINVAL)) }
        let target = try Self.target(in: folder, subfolder: subfolder, name: name)
        return try await exclusively {
            guard try self.store.folders().contains(where: { $0.id == folder && $0.isActive })
            else { throw FilingError.folderMissing(folder) }
            return try await self.perform(id, to: target, kind: kind, trigger: trigger, undoes: nil)
        }
    }

    /// Throws if one of them is not exactly one name.
    static func target(in folder: FolderID, subfolder: String?, name: String) throws -> Location {
        let names = [subfolder, name].compactMap { $0 }
        guard names.allSatisfy({ RelativePath($0)?.names.count == 1 }) else { throw FilingError.store(.other(EINVAL)) }
        return .folder(folder, path: names.joined(separator: "/").precomposedStringWithCanonicalMapping)
    }

    /// Renames the real folder. Documents in it and configured folders below it stay valid.
    ///
    /// - Parameter name: One name that `FileNamer.sanitize` would not change.
    /// - Throws: `FilingError`, or an error of the store.
    public func renameFolder(_ id: FolderID, to name: String) async throws -> Folder {
        guard !name.isEmpty, FileNamer.sanitize(name) == name else { throw FilingError.store(.other(EINVAL)) }
        return try await exclusively { try await self.renameFolder(id, to: name, kind: .folderRename, undoes: nil) }
    }

    // MARK: One after the other

    /// Runs one operation after all that were asked for before. An actor alone would start
    /// the next one at every `await`. Must not be called inside itself.
    func exclusively<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        if isBusy {
            // Whoever finishes passes the turn on, so `isBusy` stays true in between.
            await withCheckedContinuation { waiting.append($0) }
        }
        isBusy = true
        defer {
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        do {
            return try await operation()
        } catch let error as FileStoreError {
            throw FilingError.store(error)
        }
    }

    // MARK: Documents

    /// Used by UndoService and Recovery. Same steps as `move`, to any location. Only inside
    /// `exclusively`.
    ///
    /// - Parameters:
    ///   - repeated: A planned entry of the same document that did not happen. If the user had confirmed
    ///     a replaced file with it, only that file is moved.
    ///   - lastCheck: Runs directly before the move gets into the journal. If it throws, nothing happens.
    func perform(
        _ id: DocumentID, to target: Location, kind: JournalEntry.Kind, trigger: JournalEntry.Trigger,
        undoes: JournalID?, repeating repeated: JournalEntry? = nil, lastCheck: () throws -> Void = {}
    ) async throws -> Document {
        precondition(isBusy)
        try roots.check(in: files)
        try requireNothingUnfinished(for: id, except: repeated?.id)
        let folders = try store.folders()
        guard let document = try store.document(id), let source = roots.url(for: document.location, folders: folders)
        else { throw FilingError.sourceMissing }
        // Filing or correcting it is how the user confirms a replaced file.
        let isConfirmed = trigger == .user && (kind == .filing || kind == .correction)
        let (file, sha256) = try await readFile(of: document, at: source, isConfirmed: isConfirmed, folders)
        // The same content in another file can be another scan, and nobody has looked at it.
        if trigger == .automatic, file.fileID != document.fileID { throw FilingError.contentChanged }
        if let repeated, document.reasons.contains(.fileReplaced), file.fileID != repeated.fileID, sha256 != repeated.sha256 {
            throw FilingError.fileNotConfirmed
        }
        try requireFolder(of: target, folders)
        // Reading the file can take long, and the user need not wait for a turn to decide something. From
        // here on, nothing waits until the move is in the journal.
        if trigger == .automatic {
            guard document.state == .pending, document.location.isInInbox, try store.document(id) == document
            else { throw FilingError.contentChanged }
        }
        try lastCheck()
        // All of that took time since the file was read.
        guard let now = try finder.entry(at: source) else { throw FilingError.sourceMissing }
        guard now.hasVersion(of: file) else { throw FilingError.contentChanged }

        let planned = try store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: kind, trigger: trigger, documentID: id, folderID: nil,
            source: document.location, target: target, fileID: file.fileID, size: file.size, sha256: sha256,
            undoes: undoes, previousMetadata: document.location.isInInbox ? nil : document.metadata, state: .planned,
            createdAt: clock(), finishedAt: nil))
        runningMove = planned
        defer { runningMove = nil }
        fault(.afterPlanned)
        let (entry, moved) = try await carryOut(planned, from: source, of: file, folders)
        return try await completeMove(entry, as: moved, sha256: sha256, modified: moved.modified)
    }

    /// Closes the entry of a move that happened, and updates the document.
    ///
    /// - Parameter sha256: Of the file as it is now. `nil` if its content is not on the Mac and
    ///   is not the one that was moved. The next move computes it.
    /// - Parameter modified: The date of the file when its checksum was computed. `nil` if nobody has read it.
    func completeMove(
        _ entry: JournalEntry, as file: FileEntry, sha256: String?, modified: Date?
    ) async throws -> Document {
        try await flush(entry)
        guard let id = entry.documentID, var document = try store.document(id) else { throw FilingError.sourceMissing }
        document.place(at: entry.target)
        document.take(file, sha256: sha256, modified: modified)
        // Not before the move: if that fails, name and metadata still go together. Also after a crash.
        if entry.trigger == .user, entry.kind == .filing || entry.kind == .correction,
           let decision = try store.latestDecision(for: id), decision.needsMove, decision.folderID == document.folderID {
            document.metadata = decision.metadata
        } else if let undone = entry.undoes, let move = try store.journal(for: id).first(where: { $0.id == undone }) {
            document.takeBackMetadata(of: move)
        }
        if entry.target.isInInbox {
            document.state = .review
            document.reasons = [.returnedByUndo]
        } else {
            document.state = .filed
            document.reasons = []
            if entry.kind == .filing || document.filedAt == nil { document.filedAt = clock() }
        }
        try store.finish(entry.id, state: .done, document: document, folder: nil)
        return document
    }

    /// Throws if a move of this document or a folder rename was interrupted.
    func requireNothingUnfinished(for document: DocumentID, except repeated: JournalID? = nil) throws {
        let open = try store.plannedEntries().first {
            $0.id != repeated && ($0.documentID == document || $0.documentID == nil)
        }
        if let open { throw FilingError.unfinished(open.id) }
    }

    /// Asks for the download of a file that is not on the Mac, and throws.
    func requireLocal(_ file: FileEntry) throws {
        guard !file.isLocal else { return }
        // If iCloud refuses, the next attempt asks again.
        try? files.requestDownload(file.url)
        throw FileStoreError.notLocal
    }

    /// In the inbox, only the content that was processed is accepted. Elsewhere the user may
    /// have edited the file, and the entry gets what is there now.
    ///
    /// Only inside `exclusively`.
    func readFile(
        of document: Document, at url: URL, isConfirmed: Bool, _ folders: [Folder]
    ) async throws -> (FileEntry, sha256: String) {
        // Not if it was moved by hand: then the file at this place is a stranger.
        guard let file = try finder.file(of: document, folders), RelativePath(absolute: file.url) == RelativePath(absolute: url)
        else { throw FilingError.sourceMissing }
        if !isConfirmed { try document.requireConfirmed(file) }
        try requireLocal(file)
        let sha256: String
        do { sha256 = try await files.sha256(of: url) } catch FileStoreError.notFound { throw FilingError.sourceMissing }
        // Unchanged while it was read.
        guard try finder.entry(at: url) == file else { throw FilingError.contentChanged }
        if document.location.isInInbox {
            // Without a checksum, only the file ID can prove that it is the same file.
            let isSame = document.sha256.map { $0 == sha256 } ?? (file.fileID == document.fileID)
            guard isSame else { throw FilingError.contentChanged }
        } else {
            try finder.requireNotOfAnother(file, sha256, than: document)
        }
        return (file, sha256)
    }

    // MARK: Folders

    /// Only inside `exclusively`.
    ///
    /// - Parameters:
    ///   - kind: `folderRename`, or `undo`.
    ///   - repeated: A planned entry of the same folder that did not happen.
    func renameFolder(
        _ id: FolderID, to name: String, kind: JournalEntry.Kind, undoes: JournalID?, repeating repeated: JournalID? = nil
    ) async throws -> Folder {
        precondition(isBusy)
        try roots.check(in: files)
        // Any open move could be one into this folder.
        if let open = try store.plannedEntries().first(where: { $0.id != repeated }) { throw FilingError.unfinished(open.id) }
        let folders = try store.folders()
        guard let folder = folders.first(where: { $0.id == id }), let old = RelativePath(folder.path)
        else { throw FilingError.folderMissing(id) }
        guard RelativePath(name)?.names.count == 1, !roots.inboxIsInside(old) else { throw FilingError.store(.other(EINVAL)) }
        guard let item = try directory(of: folder, at: old, folders) else { throw FilingError.folderMissing(id) }
        let new = old.parent.appending(name: name)
        if new == old { return folder }
        // Also one that is missing on the disk: its documents would seem to be in this folder.
        let isTaken = folders.contains {
            $0.id != id && RelativePath($0.path) != old
                && ($0.path.lowercased() == new.text.lowercased() || ($0.isActive && $0.looksLike(new.text)))
        }
        if isTaken { throw FilingError.nameTaken }

        let planned = try store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: kind, trigger: .user, documentID: nil, folderID: id,
            source: .library(path: old.text), target: .library(path: new.text), fileID: item.fileID, size: item.size,
            sha256: nil, undoes: undoes, state: .planned, createdAt: clock(), finishedAt: nil))
        runningMove = planned
        defer { runningMove = nil }
        fault(.afterPlanned)
        let (entry, renamed) = try await carryOut(planned, from: item.url, of: nil, folders)
        return try await completeRename(entry, as: renamed)
    }

    /// Closes the entry of a rename that happened, and updates the folder.
    func completeRename(_ entry: JournalEntry, as item: FileEntry) async throws -> Folder {
        try await flush(entry)
        guard case .library(let path) = entry.target, let id = entry.folderID,
              var folder = try store.folders().first(where: { $0.id == id })
        else { throw FilingError.fileNotFound }
        folder.path = path
        folder.fileID = item.fileID
        try store.finish(entry.id, state: .done, document: nil, folder: folder)
        return folder
    }

    /// `nil` if there is no folder at this path, or the one of another folder in the list.
    private func directory(of folder: Folder, at path: RelativePath, _ folders: [Folder]) throws -> FileEntry? {
        guard let item = try finder.directory(of: folder, at: path, folders) else { return nil }
        guard let id = folder.fileID, id != item.fileID else { return item }
        // The ID can be new. But if the folder is somewhere else, the user has renamed it and made
        // another one with the old name.
        let (paths, problem) = try finder.paths(ofFoldersWithIDs: [id])
        guard paths.isEmpty, problem == nil else { throw FilingError.folderNotConfirmed(folder.id) }
        return item
    }

    private func requireFolder(of target: Location, _ folders: [Folder]) throws {
        switch target {
        case .inbox: break
        case .folder(let id, _):
            guard let folder = folders.first(where: { $0.id == id }), let path = RelativePath(folder.path),
                  try directory(of: folder, at: path, folders) != nil
            else { throw FilingError.folderMissing(id) }
        case .library: break  // Missing folders are created.
        }
        guard roots.url(for: target, folders: folders) != nil else { throw FileStoreError.other(EINVAL) }
    }

    /// Creates the folders around a document that nobody configured: normally one for the
    /// year, or those to which an undo returns it. A folder in the list is never created.
    /// Throws `.nameTaken` if there is a file or a link instead.
    private func createSubfolders(for target: Location, _ folders: [Folder]) throws {
        var url = roots.library
        let path: String
        switch target {
        case .inbox: return
        case .library(let inLibrary): path = inLibrary
        case .folder(let id, let inFolder):
            guard let folder = folders.first(where: { $0.id == id }), let outer = RelativePath(folder.path) else { return }
            url = outer.url(in: url)
            path = inFolder
        }
        for name in RelativePath(path)?.parent.names ?? [] {
            url.append(path: name, directoryHint: .notDirectory)
            if try finder.entry(at: url)?.isDirectory == true { continue }
            do {
                try files.createDirectory(url)
            } catch FileStoreError.nameTaken {
                // Fine if somebody else was faster, for example iCloud.
                guard try finder.entry(at: url)?.isDirectory == true else { throw FileStoreError.nameTaken }
            }
        }
    }

    // MARK: Moving

    /// Puts a move that happened on the disk, so that `done` is not there before the move is.
    /// If that fails, the file has moved all the same.
    ///
    /// - Throws: Only an error of the store.
    private func flush(_ entry: JournalEntry) async throws {
        let folders = try store.folders()
        // One of them can have no place anymore. The other one still has to be put on the disk.
        let source = roots.url(for: entry.source, folders: folders)?.deletingLastPathComponent()
        var items = [roots.url(for: entry.target, folders: folders), source].compactMap { $0 }
        if let path = RelativePath(of: entry.target, folders: folders)?.parent {
            // Any of them can be new.
            items += (0...path.names.count).map { path.prefix($0).url(in: roots.library) }
        } else if entry.target.isInInbox {
            items.append(roots.inbox)
        }
        try? await files.flush(items)
    }

    /// Moves the item of a planned entry and proves that it arrived. A document gets the
    /// next free name. If it did not move, the entry is closed when this throws.
    ///
    /// - Parameter read: The file of a document, as it was when its checksum was computed.
    private func carryOut(
        _ planned: JournalEntry, from source: URL, of read: FileEntry?, _ folders: [Folder]
    ) async throws -> (JournalEntry, FileEntry) {
        var entry = planned
        do {
            if entry.documentID != nil { try createSubfolders(for: entry.target, folders) }
            var number = 1
            while true {
                do {
                    try await files.moveExclusively(from: source, to: try url(for: entry, folders))
                    break
                } catch FileStoreError.nameTaken where entry.documentID != nil && number < 999 {
                    number += 1
                    entry.target = planned.target.withSuffix(number)
                    try store.retarget(entry.id, to: entry.target)
                    fault(.afterRetarget)
                }
            }
        } catch let error as FileStoreError {
            try handle(error, of: entry, from: source, folders)
        }
        fault(.afterMove)
        // The coordinator may have moved it to another place than the one it was asked for.
        guard let item = try finder.entry(at: try url(for: entry, folders)), item.fileID == entry.fileID,
              entry.documentID == nil || item.size == entry.size
        else { throw FilingError.fileNotFound }
        if let read, !item.hasVersion(of: read) {
            // An app has saved it meanwhile. A move keeps the date. If the content cannot be read now, the
            // entry stays planned as well, and `Recovery` finds out.
            guard try await files.sha256(of: item.url) == entry.sha256, try finder.entry(at: item.url) == item
            else { throw FilingError.fileNotFound }
        }
        fault(.beforeDone)
        return (entry, item)
    }

    private func url(for entry: JournalEntry, _ folders: [Folder]) throws -> URL {
        guard let url = roots.url(for: entry.target, folders: folders) else { throw FileStoreError.other(EINVAL) }
        return url
    }

    /// Closes the entry after a failed move and throws. Returns only if the item moved in
    /// spite of the error, which can happen on network volumes.
    private func handle(_ error: FileStoreError, of entry: JournalEntry, from source: URL, _ folders: [Folder]) throws {
        // Without the disk, nothing is known, and the entry stays planned.
        if error == .notFound { try roots.check(in: files) }
        let target = try url(for: entry, folders), original = try finder.entry(at: source)
        guard let original, original.fileID == entry.fileID else {
            if try finder.entry(at: target)?.fileID == entry.fileID { return }
            // Unclear, so the entry stays planned.
            guard error == .notFound else { throw error }
            // It was gone before the move. The index finds out later where it is.
            try store.finish(entry.id, state: .failed, document: nil, folder: nil)
            throw entry.folderID.map(FilingError.folderMissing) ?? .sourceMissing
        }
        if error == .notLocal {
            // iCloud took the file from the Mac just now, or the folder is not there yet.
            try store.finish(entry.id, state: .notMoved, document: nil, folder: nil)
            try requireLocal(original)
            // The error does not say what is missing, and it can be here again by now.
            try? files.requestDownload(target.deletingLastPathComponent())
            finder.requestFolder(of: target)
            throw error
        }
        let reason = error == .exclusiveRenameUnsupported ? ReviewReason.exclusiveMoveUnsupported : .moveFailed
        try store.finish(entry.id, state: .failed, document: try documentForReview(of: entry, reason), folder: nil)
        if error == .nameTaken { throw FilingError.nameTaken }
        if error == .notFound { try requireFolder(of: entry.target, folders) }
        throw error
    }

    /// The document of the entry, waiting for the user. `nil` for a folder rename.
    func documentForReview(of entry: JournalEntry, _ reason: ReviewReason) throws -> Document? {
        guard let id = entry.documentID, var document = try store.document(id) else { return nil }
        document.state = .review
        if !document.reasons.contains(reason) { document.reasons.append(reason) }
        return document
    }
}

extension Document {
    /// Sets the location and what follows from it.
    mutating func place(at location: Location) {
        self.location = location
        folderID = if case .folder(let folder, _) = location { folder } else { nil }
        if location.isInInbox { filedAt = nil }
    }

    /// Everything that the index knows about the file itself.
    ///
    /// - Parameter modified: The date that the file had when this checksum was computed. `nil` if nobody has
    ///   read it: then the known date stays as long as the checksum does, and a comparison looks again.
    mutating func take(_ file: FileEntry, sha256: String?, modified: Date?) {
        self.modified = modified ?? (sha256 == self.sha256 ? self.modified : nil)
        self.sha256 = sha256
        fileID = file.fileID
        size = file.size
    }

    /// Sets what it was before a move that no longer counts. The tags stay, because they are in no name.
    /// In the inbox, everything stays: what the user has typed is the better suggestion.
    mutating func takeBackMetadata(of move: JournalEntry) {
        guard !location.isInInbox, !move.source.isInInbox else { return }
        let tags = metadata?.tags ?? []
        // It can have had none at all. Tags are only kept together with the rest.
        let nothing = DocumentMetadata(documentType: "", sender: nil, date: nil, referenceYear: nil, title: "", tags: [])
        metadata = move.previousMetadata ?? (tags.isEmpty ? nil : nothing)
        metadata?.tags = tags
    }

    /// Throws if this file is only at the place of a document whose own file is gone. The file
    /// ID of the original stays in the index until the user has confirmed the other one.
    func requireConfirmed(_ file: FileEntry) throws {
        if reasons.contains(.fileReplaced), file.fileID != fileID { throw FilingError.fileNotConfirmed }
    }
}

extension FileEntry {
    /// True if nobody has written into the file in between, wherever it is now.
    fileprivate func hasVersion(of other: FileEntry) -> Bool {
        fileID == other.fileID && size == other.size && modified == other.modified
    }
}

extension Location {
    fileprivate func withSuffix(_ number: Int) -> Location {
        func numbered(_ text: String) -> String {
            guard let path = RelativePath(text), let name = path.names.last else { return text }
            return path.parent.appending(name: FileNamer.withSuffix(name, number)).text
        }
        return switch self {
        case .inbox(let name): .inbox(name: numbered(name))
        case .folder(let id, let path): .folder(id, path: numbered(path))
        case .library(let path): .library(path: numbered(path))
        }
    }
}
