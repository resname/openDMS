import Foundation

/// One run of `Librarian.compare`: finds out which file belongs to which document.
///
/// A file ID alone proves little, because a restored library has other ones, and then an old ID can
/// belong to the file of another document. So the strongest evidence comes first, and each file goes
/// to one document only:
/// 1. the ID in the place that the index has
/// 2. the ID and the content, anywhere
/// 3. the content in the place that the index has
/// 4. the place alone, if no file has the ID: many apps save into a new file
/// 5. the content, anywhere, if the file with the ID is neither in the library nor in the inbox
/// 6. the ID alone, if nothing speaks against it: the file was edited and moved
///
/// If two files could be the document, or two documents have a claim to one file, nothing changes.
struct LibraryComparison {
    private struct File {
        let entry: FileEntry
        /// Below the library. `nil` in an inbox that is somewhere else.
        let path: String?
        let isHidden, isInInbox: Bool
        /// The scanner of the inbox finds it.
        let isScan: Bool

        /// Nobody would look for a filed document in the trash or in the inbox.
        var canBeFiled: Bool { !isHidden && !isInInbox && path != nil }
        /// In the trash, or in a subfolder of the inbox, where nobody looks for anything.
        var isThrownAway: Bool { isHidden || (isInInbox && !isScan) }
    }

    private enum Content {
        case same, different
        /// The size fits, but the content is only in iCloud, or the index does not know it.
        case probablySame
        /// It cannot be read now.
        case unreadable
    }

    private struct FolderPlace {
        /// Where its own directory is, also if the index does not know that yet.
        let path: RelativePath?
        /// `FolderService` or the user still has to say where the folder is.
        let isUnsettled: Bool
    }

    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let finder: FileFinder
    private let clock: @Sendable () -> Date

    /// Those that are compared, in the order of the index.
    private var documents: [Document] = []
    /// The others, by their file ID. Their files cannot belong to one that is compared.
    private var others: [UInt64: [Document]] = [:]
    private var folders: [Folder] = []
    /// The file ID of every document, as the index had it, and the other way round.
    private var knownIDs: [DocumentID: UInt64] = [:], owners: [UInt64: [DocumentID]] = [:]
    /// Where the last move of a missing document should have led, if it failed.
    private var failedMoves: [DocumentID: [Location]] = [:]

    private var filesByID: [UInt64: [File]] = [:]
    private var filesByPath: [String: File] = [:]
    /// Only what can be a document of the library.
    private var filesBySize: [Int64: [File]] = [:]
    private var folderPlaces: [FolderID: FolderPlace] = [:]
    private var settledFolders: [Folder] = []
    /// Library and inbox were searched completely, twice.
    private var isComplete = false
    /// File IDs that an earlier search has found, and the last one has not.
    private var moving: Set<UInt64> = []

    /// Documents that have no file yet. The others say who else could have a claim to a file.
    private var open: Set<DocumentID> = []
    private var documentsBySize: [Int64: [Document]] = [:], documentsByPlace: [String: [Document]] = [:]
    /// File IDs of files that have their document.
    private var taken: Set<UInt64> = []
    /// Their own files are thrown away, unchanged. So whatever is in their places is something else.
    private var thrownAway: Set<DocumentID> = []
    private var checksums: [UInt64: String?] = [:]
    private var report = ComparisonReport()

    init(files: any FileStore, store: any Store, roots: Roots, filer: Filer, clock: @escaping @Sendable () -> Date) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.clock = clock
        finder = FileFinder(files: files, store: store, roots: roots)
    }

    mutating func run() async throws -> ComparisonReport {
        try finder.checkRoots()
        try readIndex()
        try search()
        try await settleReplacedFilesInInbox()

        open = Set(documents.map(\.id))
        documentsBySize = Dictionary(grouping: documents, by: \.size)
        documentsByPlace = Dictionary(grouping: documents.filter { $0.state != .missing }) { place(of: $0) ?? "" }
        try await takeFilesInPlace()
        try await takeFilesWithIDAndContent()
        try await findThrownAwayFiles()
        try await takeSameContentInPlace()
        var before = -1
        // Again after each change, because a file in the way can have its document by then.
        while before != open.count {
            before = open.count
            try await takeNewFilesInPlace()
            try await takeSameContentAnywhere()
            try await takeEditedFiles()
        }
        try await offerReplacedFiles()
        try await closeTheRest()

        let order = Dictionary(uniqueKeysWithValues: documents.enumerated().map { ($1.id, $0) })
        for list in [\ComparisonReport.moved, \.changed, \.missing, \.returned, \.inInbox, \.unchecked] {
            report[keyPath: list].sort { order[$0, default: 0] < order[$1, default: 0] }
        }
        return report
    }

    // MARK: Index

    private mutating func readIndex() throws {
        folders = try store.folders()
        let planned = try store.plannedEntries(), unsettled = Set((planned + (try store.entriesToCheck())).compactMap(\.documentID))
        for document in try store.documents(in: Set(DocumentState.allCases)) {
            knownIDs[document.id] = document.fileID
            owners[document.fileID, default: []].append(document.id)
            if !unsettled.contains(document.id), !document.location.isInInbox || document.state == .missing {
                documents.append(document)
            } else {
                others[document.fileID, default: []].append(document)
            }
        }
        for document in documents where document.state == .missing {
            guard let last = try store.journal(for: document.id).first, last.state == .failed else { continue }
            failedMoves[document.id] = [last.target, last.source].filter { !$0.isInInbox }
        }
    }

    /// Where the file should be. `nil` in the inbox, and if nobody knows where the folder is.
    private func place(of location: Location) -> String? {
        switch location {
        case .inbox: nil
        case .library(let path): RelativePath(path)?.text
        case .folder(let id, let path): RelativePath(path).flatMap { path in folderPlaces[id]?.path?.appending(path).text }
        }
    }

    private func place(of document: Document) -> String? { place(of: document.location) }

    private func isFolderUnsettled(_ document: Document) -> Bool {
        guard case .folder(let id, _) = document.location else { return false }
        return folderPlaces[id]?.isUnsettled == true
    }

    private func openDocuments() -> [Document] { documents.filter { open.contains($0.id) } }

    // MARK: Disk

    /// Once if everything is where the index says. Otherwise until two searches were complete, see
    /// `FileFinder.file(withID:)`.
    private mutating func search() throws {
        var completeSearches = 0, seen: Set<UInt64> = []
        for _ in 1...FileFinder.maximumSearches {
            let (found, problem) = try finder.search { try Task.checkCancellation() }
            take(found)
            seen.formUnion(filesByID.keys)
            if problem == nil { completeSearches += 1 }
            if let problem, problem != FileFinder.changed { break }
            if completeSearches == 2 || !needsAnotherLook() { break }
        }
        isComplete = completeSearches == 2
        moving = seen.subtracting(filesByID.keys)
    }

    private mutating func take(_ found: [(item: FileEntry, isHidden: Bool)]) {
        (filesByID, filesByPath, filesBySize) = ([:], [:], [:])
        let library = RelativePath(absolute: roots.library)
        var directories: [(fileID: UInt64, path: RelativePath)] = []
        for (item, isHidden) in found {
            let path = library.flatMap { RelativePath(absolute: item.url)?.rest(after: $0) }
            let isInInbox = path.map(roots.isInInbox) ?? true
            if item.isDirectory {
                if let path, !isHidden, !isInInbox { directories.append((item.fileID, path)) }
                continue
            }
            let isScan = !isHidden && roots.location(of: item.url, folders: [])?.isInInbox == true
            let file = File(entry: item, path: path?.text, isHidden: isHidden, isInInbox: isInInbox, isScan: isScan)
            filesByID[item.fileID, default: []].append(file)
            if let path { filesByPath[path.text] = file }
            if file.canBeFiled, item.kind != nil { filesBySize[item.size, default: []].append(file) }
        }
        takeFolders(directories)
    }

    private mutating func takeFolders(_ directories: [(fileID: UInt64, path: RelativePath)]) {
        let byID = Dictionary(directories.map { ($0.fileID, $0.path) }) { first, _ in first }
        let byPath = Dictionary(directories.map { ($0.path.text, $0.fileID) }) { first, _ in first }
        settledFolders = folders.filter { folder in
            guard let id = byPath[folder.path] else { return false }
            return folder.fileID == nil || folder.fileID == id
        }
        func isUnsettled(_ folder: Folder) -> Bool {
            // Nobody asks about one that the user has removed.
            guard folder.isActive || folder.lostPath != nil, !settledFolders.contains(where: { $0.id == folder.id }) else { return false }
            return folder.lostPath != nil || byPath[folder.path] != nil || folder.fileID.flatMap { byID[$0] } != nil
        }
        let unsettled = folders.filter(isUnsettled)
        folderPlaces = Dictionary(uniqueKeysWithValues: folders.map { folder in
            let path = RelativePath(folder.path)
            let isInside = path.map { path in
                unsettled.contains { RelativePath($0.path).flatMap { path.rest(after: $0) } != nil }
            } ?? false
            let isUnsettled = isUnsettled(folder) || (isInside && !settledFolders.contains { $0.id == folder.id })
            let own = isUnsettled ? folder.fileID.flatMap { byID[$0] } : nil
            return (folder.id, FolderPlace(path: own ?? path, isUnsettled: isUnsettled))
        })
    }

    private func needsAnotherLook() -> Bool {
        documents.contains { document in
            if fileInPlace(of: document) != nil { return false }
            guard document.state == .missing else { return true }
            return filesByID[document.fileID] != nil
                || failedMoves[document.id, default: []].contains { place(of: $0).flatMap { filesByPath[$0] } != nil }
                || filesBySize[document.size, default: []].contains { owners[$0.entry.fileID] == nil }
        }
    }

    /// The file with the ID of the document, exactly where it should be.
    private func fileInPlace(of document: Document) -> File? {
        place(of: document).flatMap { place in filesByID[document.fileID]?.first { $0.path == place } }
    }

    /// The file with the ID of the document, somewhere in the library.
    private func fileElsewhere(of document: Document) -> File? {
        filesByID[document.fileID]?.filter { $0.canBeFiled && !taken.contains($0.entry.fileID) }
            .min { ($0.path ?? "") < ($1.path ?? "") }
    }

    /// Something in the place of the document that could be a document, and has none yet.
    private func stranger(at location: Location) -> File? {
        guard let file = place(of: location).flatMap({ filesByPath[$0] }), file.entry.kind != nil,
              !file.isInInbox, !taken.contains(file.entry.fileID)
        else { return nil }
        return file
    }

    // MARK: Content

    private mutating func content(of file: File, comparedTo document: Document) async throws -> Content {
        guard file.entry.size == document.size else { return .different }
        guard let expected = document.sha256, file.entry.isLocal else { return .probablySame }
        guard let sha256 = try await checksum(of: file) else { return .unreadable }
        return sha256 == expected ? .same : .different
    }

    /// `nil` if it cannot be read now. Never asks for a placeholder.
    private mutating func checksum(of file: File) async throws -> String? {
        guard file.entry.isLocal else { return nil }
        if let known = checksums[file.entry.fileID] { return known }
        try Task.checkCancellation()
        var sha256 = try? await files.sha256(of: file.entry.url)
        try Task.checkCancellation()
        // Unchanged while it was read.
        if (try? files.entry(at: file.entry.url)) != file.entry { sha256 = nil }
        checksums[file.entry.fileID] = .some(sha256)
        return sha256
    }

    /// True if the file belongs to a document that is not compared, for example one from the inbox.
    private mutating func belongsToOthers(_ file: File) async throws -> Bool {
        for other in others[file.entry.fileID, default: []] {
            // Otherwise the ID was reused.
            if try await content(of: file, comparedTo: other) != .different { return true }
        }
        return false
    }

    /// True if another document has this content, or an open one could have it.
    private mutating func isContentOfAnother(_ file: File, than document: Document) async throws -> Bool {
        for other in documentsBySize[file.entry.size, default: []] where other.id != document.id {
            let content = try await content(of: file, comparedTo: other)
            if content == .same || (content != .different && open.contains(other.id)) { return true }
        }
        return false
    }

    private func isIDOfAnother(_ file: File, than document: Document) -> Bool {
        owners[file.entry.fileID, default: []].contains { $0 != document.id }
    }

    /// Open documents that should be where this file is.
    private func claimants(to file: File, otherThan document: Document) -> [Document] {
        documentsByPlace[file.path ?? "", default: []].filter {
            $0.id != document.id && open.contains($0.id) && !thrownAway.contains($0.id)
        }
    }

    // MARK: Evidence

    private mutating func takeFilesInPlace() async throws {
        for document in documents {
            guard let file = fileInPlace(of: document) else { continue }
            // Edited in place. With its new content it can be recognized later. An edit that keeps the
            // size goes unnoticed, because nobody reads the whole library every hour.
            guard file.entry.size != document.size else {
                try await take(file, for: document)
                continue
            }
            let sha256 = try await checksum(of: file)
            if sha256 != nil || !file.entry.isLocal {
                try await take(file, for: document, sha256: sha256)
            } else {
                // It can be read later.
                try await take(file, for: document)
            }
        }
    }

    private mutating func takeFilesWithIDAndContent() async throws {
        for document in openDocuments() {
            guard let file = fileElsewhere(of: document), try await content(of: file, comparedTo: document) == .same else { continue }
            try await take(file, for: document)
        }
    }

    private mutating func findThrownAwayFiles() async throws {
        for document in openDocuments() {
            guard let file = filesByID[document.fileID]?.first(where: \.isThrownAway),
                  try await content(of: file, comparedTo: document) == .same
            else { continue }
            thrownAway.insert(document.id)
        }
    }

    /// iCloud or a backup has given the file a new ID.
    private mutating func takeSameContentInPlace() async throws {
        for document in openDocuments() {
            for location in [document.location] + failedMoves[document.id, default: []] {
                guard let file = stranger(at: location), try await content(of: file, comparedTo: document) == .same,
                      try await !belongsToOthers(file)
                else { continue }
                try await take(file, for: document)
                break
            }
        }
    }

    private mutating func takeNewFilesInPlace() async throws {
        guard isComplete else { return }
        for document in openDocuments() {
            guard document.state != .missing, !document.reasons.contains(.fileReplaced), !isFolderUnsettled(document),
                  isNowhere(document), let file = stranger(at: document.location), !isIDOfAnother(file, than: document),
                  try await !isContentOfAnother(file, than: document)
            else { continue }
            let sha256 = try await checksum(of: file)
            // It can be read later, and then it may turn out to be another document.
            if file.entry.isLocal, sha256 == nil { continue }
            let isUnchanged = !file.entry.isLocal && file.entry.size == document.size
            try await take(file, for: document, sha256: isUnchanged ? document.sha256 : sha256)
        }
    }

    private mutating func takeSameContentAnywhere() async throws {
        guard isComplete else { return }
        for document in openDocuments() {
            // An ID that belongs to another document by now says nothing.
            if let file = fileElsewhere(of: document), try await !isContentOfAnother(file, than: document) { continue }
            if moving.contains(document.fileID) || isScan(document) { continue }
            let name = place(of: document).flatMap { RelativePath($0)?.names.last }
            // The same name first, if there are several copies.
            let candidates = filesBySize[document.size, default: []].filter { !taken.contains($0.entry.fileID) }
                .sorted { a, b in
                    let hasName = (a.path?.hasSuffix("/\(name ?? "")") == true, b.path?.hasSuffix("/\(name ?? "")") == true)
                    return hasName.0 == hasName.1 ? (a.path ?? "") < (b.path ?? "") : hasName.0
                }
            for file in candidates {
                guard try await content(of: file, comparedTo: document) == .same, try await !belongsToOthers(file) else { continue }
                try await take(file, for: document)
                break
            }
        }
    }

    private mutating func takeEditedFiles() async throws {
        for document in openDocuments() {
            guard let file = fileElsewhere(of: document) else { continue }
            let content = try await content(of: file, comparedTo: document)
            if content == .unreadable { continue }
            func isPossible(_ other: Int64) -> Bool { content == .different || other == file.entry.size }
            if document.state != .missing, let stranger = stranger(at: document.location), isPossible(stranger.entry.size) { continue }
            if claimants(to: file, otherThan: document).contains(where: { isPossible($0.size) }) { continue }
            let sha256 = content == .different ? try await checksum(of: file) : document.sha256
            if file.entry.isLocal, sha256 == nil, content == .different { continue }
            try await take(file, for: document, sha256: sha256)
        }
    }

    /// `Recovery` calls a document missing if it cannot tell whose files are at both places of its last
    /// move. If there is one that nobody else has, the user can say if it is the document.
    private mutating func offerReplacedFiles() async throws {
        guard isComplete else { return }
        for document in openDocuments() where isNowhere(document) {
            for location in failedMoves[document.id, default: []] {
                guard let file = stranger(at: location), !isIDOfAnother(file, than: document),
                      claimants(to: file, otherThan: document).isEmpty
                else { continue }
                var found = document
                found.place(at: self.location(of: file, for: document))
                found.state = .review
                if !found.reasons.contains(.fileReplaced) { found.reasons.append(.fileReplaced) }
                taken.insert(file.entry.fileID)
                open.remove(document.id)
                // Nobody knows yet whether the text is the one of this file.
                if try await save(found, insteadOf: document, file, forgetsText: true) { report.returned.append(document.id) }
                break
            }
        }
    }

    private mutating func closeTheRest() async throws {
        // Without the disk, everything would look as if it were missing.
        if !open.isEmpty { try finder.checkRoots() }
        for document in openDocuments() {
            open.remove(document.id)
            if isScan(document) {
                report.inInbox.append(document.id)
                continue
            }
            if document.state == .missing { continue }
            if try await !isGone(document) {
                // The user is asked about a replaced file already.
                let isInReview = document.reasons.contains(.fileReplaced) && stranger(at: document.location) != nil
                if !isInReview { report.unchecked.append(document.id) }
                continue
            }
            var missing = document
            missing.state = .missing
            if try await save(missing, insteadOf: document, nil) {
                report.missing.append(document.id)
            } else {
                report.unchecked.append(document.id)
            }
        }
    }

    /// Its file is in the inbox. A copy in the library is another document then.
    private func isScan(_ document: Document) -> Bool { filesByID[document.fileID]?.contains(where: \.isScan) == true }

    /// No file has the ID, not even one that the user has thrown away.
    private func isNowhere(_ document: Document) -> Bool {
        filesByID[document.fileID] == nil && !moving.contains(document.fileID)
    }

    /// True only if no file can be the document.
    private mutating func isGone(_ document: Document) async throws -> Bool {
        guard isComplete, !isFolderUnsettled(document), !moving.contains(document.fileID), fileElsewhere(of: document) == nil
        else { return false }
        if thrownAway.contains(document.id) { return true }
        if let file = stranger(at: document.location), try await !isCertainlyOfOthers(file) { return false }
        for file in filesBySize[document.size, default: []] where !taken.contains(file.entry.fileID) {
            switch try await content(of: file, comparedTo: document) {
            case .different: continue
            case .same, .probablySame, .unreadable:
                if try await !isCertainlyOfOthers(file) { return false }
            }
        }
        return true
    }

    private mutating func isCertainlyOfOthers(_ file: File) async throws -> Bool {
        for other in others[file.entry.fileID, default: []] {
            if try await content(of: file, comparedTo: other) == .same { return true }
        }
        return false
    }

    // MARK: Changing the index

    /// The file is the one of the document.
    ///
    /// - Parameter sha256: Only if the content may have changed.
    private mutating func take(_ file: File, for document: Document, sha256: String?? = nil) async throws {
        taken.insert(file.entry.fileID)
        open.remove(document.id)
        var found = document
        let location = location(of: file, for: document)
        if location != document.location { found.place(at: location) }
        found.fileID = file.entry.fileID
        if let sha256 {
            found.size = file.entry.size
            found.sha256 = sha256
        }
        if document.state == .missing || document.reasons.contains(.fileReplaced) {
            // What was open about it in the inbox does not matter in the library.
            let lasting: [ReviewReason] = [.foundAtOldPlace, .bothCopiesFound, .moveFailed, .exclusiveMoveUnsupported]
            found.reasons = document.location.isInInbox ? [] : document.reasons.filter(lasting.contains)
            found.state = found.reasons.isEmpty ? .filed : .review
            if found.filedAt == nil { found.filedAt = clock() }
        }
        guard found != document else { return }
        let isChanged = found.size != document.size || found.sha256 != document.sha256
        guard try await save(found, insteadOf: document, file, forgetsText: isChanged) else {
            report.unchecked.append(document.id)
            return
        }
        if isChanged { report.changed.append(document.id) }
        if document.state == .missing {
            report.returned.append(document.id)
        } else if file.path != place(of: document) {
            report.moved.append(document.id)
        }
    }

    /// Only in folders whose place is certain. The others can get another one.
    private func location(of file: File, for document: Document) -> Location {
        if file.path == place(of: document), case .folder = document.location { return document.location }
        return roots.location(of: file.entry.url, folders: settledFolders) ?? document.location
    }

    /// Changes one document, if everything is still as it was found. Moves only wait for this.
    ///
    /// - Parameter file: `nil` if there is none.
    private func save(
        _ found: Document, insteadOf document: Document, _ file: File?, forgetsText: Bool = false
    ) async throws -> Bool {
        try await filer.exclusively { [files, store, roots, knownIDs] in
            guard try store.document(document.id) == document,
                  try !store.plannedEntries().contains(where: { $0.documentID == nil || $0.documentID == document.id })
            else { return false }
            let folders = try store.folders()
            if let file {
                guard (try? files.entry(at: file.entry.url)) == file.entry else { return false }
                // The app can have filed another document there meanwhile.
                if let owner = try store.document(fileID: file.entry.fileID), owner.id != document.id,
                   knownIDs[owner.id] != file.entry.fileID { return false }
                if found.location != document.location {
                    guard let url = roots.url(for: found.location, folders: folders),
                          RelativePath(absolute: url) == RelativePath(absolute: file.entry.url)
                    else { return false }
                }
            } else {
                try roots.check(in: files)
                do {
                    if let url = roots.url(for: document.location, folders: folders),
                       try files.entry(at: url)?.fileID == document.fileID { return false }
                } catch is FileStoreError {
                    // For example in a hidden folder that cannot be read.
                    return false
                }
            }
            if forgetsText { try store.saveWithoutText(found) } else { try store.save(found) }
            return true
        }
    }

    // MARK: Inbox

    /// An undo was interrupted, and iCloud has given the file another ID. Everything else in the inbox is
    /// up to those who scan it.
    private func settleReplacedFilesInInbox() async throws {
        for document in others.values.joined()
        where document.state != .missing && document.location.isInInbox && document.reasons.contains(.fileReplaced) {
            guard let url = roots.url(for: document.location, folders: folders), let item = try? files.entry(at: url),
                  item.fileID != document.fileID, item.size == document.size, item.isLocal, item.kind != nil,
                  let sha256 = try? await files.sha256(of: url), sha256 == document.sha256
            else { continue }
            var found = document
            found.fileID = item.fileID
            found.state = .review
            found.reasons = [.returnedByUndo]
            _ = try await save(found, insteadOf: document, File(entry: item, path: nil, isHidden: false, isInInbox: true, isScan: true))
        }
    }
}
