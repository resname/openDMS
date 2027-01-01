import Foundation

public enum FolderSelection: Equatable, Sendable {
    case existing(FolderID)
    /// Directly in the library. Created only when the decision is carried out, as `FolderService.usableName`.
    case new(name: String)
}

/// What the user says about a document. Date, sender and type can be empty.
public struct Confirmation: Equatable, Sendable {
    public var folder: FolderSelection
    public var metadata: DocumentMetadata

    public init(folder: FolderSelection, metadata: DocumentMetadata) {
        self.folder = folder
        self.metadata = metadata
    }
}

public enum ReviewError: Error, Equatable {
    /// The user has moved the file without the app, for example on the iPhone. Nothing was moved now, and
    /// the index says where the file is. Show the document again.
    case movedByHand
    /// Something else has the name of the new folder: another folder in the list that looks the same, a
    /// file, or the inbox.
    case folderNameTaken
    /// No folder can have this name, see `FolderService.usableName`.
    case folderNameInvalid
    /// The document is not in the inbox, so it can neither stay there nor be processed.
    case notInInbox
}

/// Carries out what the user decides about a document. The user always wins, whatever the checks say.
///
/// Every decision waits for a running move and is carried out in one step that nothing of the engine can
/// get into. So it can come at any time.
public struct ReviewService: Sendable {
    private let store: any Store
    private let files: any FileStore
    private let roots: Roots
    private let filer: Filer
    private let finder: FileFinder
    private let folders: FolderService
    private let now: @Sendable () -> Date
    private let storeChanged: @Sendable (_ error: (any Error)?) async -> Void

    /// - Parameters:
    ///   - parts: Those of the engine.
    ///   - storeChanged: Called after every decision, also after one that failed, with its error. Has to make
    ///     the engine look what there is to do now, see `Engine.storeChanged`.
    public init(_ parts: EngineParts, storeChanged: @escaping @Sendable (_ error: (any Error)?) async -> Void) {
        store = parts.store
        files = parts.files
        roots = parts.roots
        filer = parts.filer
        now = parts.now
        finder = FileFinder(files: files, store: store, roots: roots)
        folders = FolderService(files: files, store: store, roots: roots, filer: filer)
        self.storeChanged = storeChanged
    }

    /// The name that the file gets, without the number that it needs if the name is taken.
    public func proposedName(for id: DocumentID, metadata: DocumentMetadata) throws -> String {
        guard let document = try store.document(id) else { throw FilingError.sourceMissing }
        return name(for: document, metadata.cleaned)
    }

    /// Files a document that waits for the user.
    ///
    /// - Throws: `FilingError`, `ReviewError`, `CancellationError`, or an error of the store. The document
    ///   then goes on as before, unless the error says something about its file. But the app never files it
    ///   alone anymore.
    public func confirm(_ id: DocumentID, _ confirmation: Confirmation) async throws -> Document {
        try await decide(id, confirmation) { document in
            // While the user looked at it, the app can have filed it alone. Then this corrects it.
            if document.state == .filed, try isFiledByHand(id) { throw ReviewError.movedByHand }
            return true
        }
    }

    /// Changes folder, name or metadata of a filed document. Moves nothing if the place stays the same.
    ///
    /// - Throws: As `confirm`. After a failed move, the metadata are as before, so that they match the
    ///   name of the file.
    public func correct(_ id: DocumentID, _ confirmation: Confirmation) async throws -> Document {
        try await decide(id, confirmation) { $0.state != .filed }
    }

    /// The file stays where it is, and the app does nothing with it until `processAgain` or until its
    /// content changes.
    public func leaveInInbox(_ id: DocumentID) async throws {
        try await change(id) { document in
            try await filer.requireNothingUnfinished(for: id)
            guard document.location.isInInbox else { throw ReviewError.notInInbox }
            try roots.check(in: files)
            // Nobody looks for the file of a document that stays there, so it has to be there now.
            var document = try await follow(document, selection: nil)
            document.state = .leftInInbox
            try store.save(document)
        }
    }

    /// Reads the document again and asks the model again, with a new count of attempts. What only the user
    /// can settle stays: such a document is not filed alone.
    public func processAgain(_ id: DocumentID) async throws {
        try await change(id) { document in
            try await filer.requireNothingUnfinished(for: id)
            guard document.location.isInInbox else { throw ReviewError.notInInbox }
            var document = document
            document.state = .pending
            document.reasons = document.reasons.filter(\.isForTheUserAlone)
            try store.save(document)
            try store.setAttempts(0, for: id)
        }
    }

    // MARK: One decision

    private func change<Value: Sendable>(
        _ id: DocumentID, _ work: @Sendable (Document) async throws -> Value
    ) async throws -> Value {
        let result: Result<Value, any Error>
        do {
            result = .success(try await filer.exclusively {
                guard let document = try store.document(id) else { throw FilingError.sourceMissing }
                return try await work(document)
            })
        } catch FilingError.store(.notLocal) where Task.isCancelled {
            // `FileStore` says the same for both. This one says nothing about iCloud.
            result = .failure(CancellationError())
        } catch {
            result = .failure(error)
        }
        // Also after an error: the document can be pending, or `Recovery` has to find out what happened.
        await storeChanged(result.error)
        return try result.get()
    }

    /// - Parameter isConfirmed: Whether the user decides about the whole document, and not only about what is
    ///   different now.
    private func decide(
        _ id: DocumentID, _ confirmation: Confirmation, _ isConfirmed: @Sendable (Document) throws -> Bool
    ) async throws -> Document {
        try await change(id) { document in
            var known = document
            if document.location.isInInbox, document.state != .filed, document.state != .missing {
                // Before anything can fail. Also if the engine works on it: what it finds out does not count
                // anymore, and it starts again.
                known.reserveForTheUser()
                if known != document { try store.save(known) }
            }
            do {
                if case .new(let name) = confirmation.folder, FolderService.usableName(for: name) == nil {
                    throw ReviewError.folderNameInvalid
                }
                try await filer.requireNothingUnfinished(for: id)
                return try await carryOut(confirmation, for: known, isConfirmed: isConfirmed(known))
            } catch {
                // If this fails, the document waits for the user, or the next scan notices the new content.
                if error as? FilingError == .contentChanged { try? await readAgain(id) } else { try? goOn(as: known) }
                throw error
            }
        }
    }

    private func carryOut(_ confirmation: Confirmation, for known: Document, isConfirmed: Bool) async throws -> Document {
        try roots.check(in: files)
        let document = try await follow(known, selection: confirmation.folder), metadata = confirmation.metadata.cleaned
        // That says nothing about the folder, so it is never a decision.
        let isOnlyTags = !isConfirmed && document.metadata?.withTags(metadata.tags) == metadata
        if isOnlyTags, confirmation.folder == document.folderID.map(FolderSelection.existing) {
            // Needs neither the file nor its content.
            return try save(document, metadata)
        }
        let (file, sha256) = try await read(document)
        let folder = try folder(for: confirmation.folder, document)
        // A new folder can change the place of others.
        guard let document = try store.document(known.id) else { throw FilingError.sourceMissing }
        let target = target(in: folder, for: document, metadata)
        if isOnlyTags, target == document.location { return try save(document, metadata) }
        let decision = try decision(for: document, folder, metadata, needsMove: target != document.location)
        guard decision.needsMove else {
            var accepted = document
            accepted.take(file, sha256: sha256, modified: file.modified)
            accepted.place(at: document.location)
            accepted.state = .filed
            accepted.reasons = []
            accepted.filedAt = document.filedAt ?? now()
            // First, so that a decision never counts for something that was not saved.
            accepted.metadata = metadata
            // It was edited, and nobody else would notice that anymore.
            let isEdited = document.sha256 != nil && document.sha256 != sha256
            if isEdited { try store.saveWithoutText(accepted) } else { try store.save(accepted) }
            try store.save(decision)
            return accepted
        }
        // `Filer` takes the metadata from it when the file has moved, and so does `Recovery`.
        try store.save(decision)
        return try await filer.perform(
            known.id, to: target, kind: document.location.isInInbox ? .filing : .correction, trigger: .user, undoes: nil)
    }

    private func save(_ document: Document, _ metadata: DocumentMetadata) throws -> Document {
        var document = document
        document.metadata = metadata
        try store.save(document)
        return document
    }

    /// A failed move says nothing about the document. It is still analyzed, or it still stays in the inbox.
    private func goOn(as known: Document) throws {
        guard ![.review, .filed, .missing].contains(known.state), var document = try store.document(known.id),
              document.state == .review, document.location.isInInbox,
              try !store.plannedEntries().contains(where: { $0.documentID == known.id })
        else { return }
        document.state = known.state
        document.reasons = known.reasons
        try store.save(document)
    }

    private func readAgain(_ id: DocumentID) async throws {
        guard var document = try store.document(id), document.location.isInInbox,
              let url = roots.url(for: document.location, folders: []), let file = try finder.entry(at: url)
        else { return }
        // Then the next scan finds out whose file it is.
        if file.fileID != document.fileID, try await finder.hasContentOfAnother(file, than: document) { return }
        document.readAgain(file)
        try store.save(document)
        try store.setAttempts(0, for: id)
    }

    // MARK: The file

    /// The document as it is now. Corrects the index if the file was moved or deleted without the app.
    ///
    /// - Parameter selection: What the user has chosen. `nil` if the file has to be in the inbox.
    /// - Throws: If that settles what the user wanted to decide, or if the user could not know of it.
    private func follow(_ known: Document, selection: FolderSelection?) async throws -> Document {
        // Otherwise a folder that was renamed in Finder would seem to be another one. This can change the
        // place of the document in the index.
        let unchecked = try self.folders.refreshNow().unchecked
        if let id = known.folderID, unchecked.contains(id) {
            // Throws if a folder around it has to be downloaded first. Then there is nothing to decide.
            if let place = roots.url(for: known.location, folders: try store.folders()) { _ = try finder.entry(at: place) }
            // Its place says nothing now, and the document would leave its folder.
            throw FilingError.folderNotConfirmed(id)
        }
        let known = try store.document(known.id) ?? known, folders = try store.folders(), file: FileEntry, location: Location
        do {
            (file, location) = try await finder.currentFile(of: known, isConfirmed: true, folders)
            if finder.isHidden(file) { throw FilingError.fileNotFound }
        } catch FilingError.fileNotFound, FilingError.fileNotConfirmed {
            // Without the disk, every document would look like this.
            try finder.checkRoots()
            var gone = known
            gone.state = .missing
            try store.save(gone)
            throw FilingError.sourceMissing
        }
        var document = try store.document(known.id) ?? known
        guard location != known.location || known.state == .missing else { return document }
        if file.fileID != document.fileID {
            try await filer.requireLocal(file)
            try await finder.requireNotOfAnother(file, than: document)
        }
        document.fileID = file.fileID
        if known.location.isInInbox, !location.isInInbox {
            document.fileByHand(at: location, now())
            try store.save(document)
            throw ReviewError.movedByHand
        }
        document.place(at: location)
        if location.isInInbox, !known.location.isInInbox || known.state == .missing {
            document.state = .review
            document.reserveForTheUser()
        } else if known.state == .missing {
            document.state = .filed
        }
        try store.save(document)
        // The user saw the old folder and did not choose it: it was only there.
        if let selection, selection == known.folderID.map(FolderSelection.existing), document.folderID != known.folderID {
            throw ReviewError.movedByHand
        }
        return document
    }

    /// True if no move of the app has brought the document to the library.
    private func isFiledByHand(_ id: DocumentID) throws -> Bool {
        try store.journal(for: id).first { $0.state == .done }?.target.isInInbox ?? true
    }

    /// Makes sure that the file can be moved, before anything is created or saved for it.
    private func read(_ document: Document) async throws -> (FileEntry, sha256: String) {
        let folders = try store.folders()
        guard let url = roots.url(for: document.location, folders: folders) else { throw FilingError.sourceMissing }
        return try await filer.readFile(of: document, at: url, isConfirmed: true, folders)
    }

    // MARK: Folder and name

    private func folder(for selection: FolderSelection, _ document: Document) throws -> Folder {
        switch selection {
        case .existing(let id):
            // One that the user took out of the list keeps its documents, and they can be renamed.
            guard let folder = try store.folders().first(where: { $0.id == id && ($0.isActive || id == document.folderID) })
            else { throw FilingError.folderMissing(id) }
            return folder
        case .new(let name):
            guard let name = FolderService.usableName(for: name) else { throw ReviewError.folderNameInvalid }
            do { return try folders.addForDocument(name) } catch FilingError.nameTaken { throw ReviewError.folderNameTaken }
        }
    }

    /// The same place as now if nothing in it changes, also if the user has made a subfolder for it, or if
    /// the name has a number.
    private func target(in folder: Folder, for document: Document, _ metadata: DocumentMetadata) -> Location {
        var parent = (folder.subfolderPerYear ? metadata.referenceYear : nil).map { "\($0)/" } ?? ""
        let name = name(for: document, metadata)
        if case .folder(folder.id, let path) = document.location, let path = RelativePath(path) {
            let keepsYear = document.metadata.map { $0.referenceYear == metadata.referenceYear } ?? false
            if !folder.subfolderPerYear || keepsYear { parent = path.parent.names.map { $0 + "/" }.joined() }
            if path.text == parent + document.fileName, document.fileName == name || isNumbered(document, metadata) {
                return document.location
            }
        }
        return .folder(folder.id, path: parent + name)
    }

    /// In the library, a name stays as long as nothing changes that is in it: the user can have given it.
    private func name(for document: Document, _ metadata: DocumentMetadata) -> String {
        let new = computedName(for: document, metadata)
        let isSame = document.metadata.map { computedName(for: document, $0) } == new
        return !document.location.isInInbox && isSame && !isNumbered(document, metadata) ? document.fileName : new
    }

    private func computedName(for document: Document, _ metadata: DocumentMetadata) -> String {
        // The extension never changes, and the user can have renamed the file.
        let extensions = [document.fileName, document.originalName].map { RelativePath($0)?.fileExtension }
        return FileNamer.name(
            for: metadata, originalName: extensions[0] == extensions[1] ? document.originalName : document.fileName)
    }

    /// True if the file already has its name, with a number because the name was taken. If the name was
    /// another one before, the number can have been a part of the title.
    private func isNumbered(_ document: Document, _ metadata: DocumentMetadata) -> Bool {
        let name = computedName(for: document, metadata)
        guard document.metadata.map({ computedName(for: document, $0) }) == name,
              let match = document.fileName.firstMatch(of: /\ \(([1-9][0-9]{0,2})\)(\.[A-Za-z0-9]{1,16})?$/),
              let number = Int(match.1)
        else { return false }
        return number > 1 && FileNamer.withSuffix(name, number) == document.fileName
    }

    private func decision(
        for document: Document, _ folder: Folder, _ metadata: DocumentMetadata, needsMove: Bool
    ) throws -> Decision {
        let suggestion = try store.latestSuggestion(for: document.id)?.suggestion
        return Decision(
            documentID: document.id, folderID: folder.id, metadata: metadata,
            folderCorrect: suggestion.map {
                ($0.folderName ?? $0.suggestedFolder.flatMap(FolderService.usableName)) == folder.path
            } ?? false,
            dateCorrect: suggestion.map { $0.metadata.date == metadata.date } ?? false,
            senderCorrect: suggestion.map { $0.metadata.cleaned.sender == metadata.sender } ?? false, decidedAt: now(),
            needsMove: needsMove)
    }
}

extension Document {
    /// As it is now.
    fileprivate var fileName: String {
        let path = switch location {
        case .inbox(let path), .folder(_, let path), .library(let path): path
        }
        return RelativePath(path)?.names.last ?? originalName
    }
}

extension DocumentMetadata {
    /// As the user means it: without white space around the texts, and an empty sender is none.
    fileprivate var cleaned: DocumentMetadata {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var result = self
        result.documentType = trimmed(documentType)
        result.title = trimmed(title)
        result.sender = sender.map(trimmed).flatMap { $0.isEmpty ? nil : $0 }
        result.tags = tags.map(trimmed).filter { !$0.isEmpty }
        return result
    }

    fileprivate func withTags(_ tags: [String]) -> DocumentMetadata {
        var result = self
        result.tags = tags
        return result
    }
}

extension Result {
    fileprivate var error: Failure? { if case .failure(let error) = self { error } else { nil } }
}
