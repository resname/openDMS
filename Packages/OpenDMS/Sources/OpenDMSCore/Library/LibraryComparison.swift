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
extension Document {
    /// For one in the library that was missing or had another file in its place. Everything else stays as it is.
    mutating func fileIsFound(since before: Document, _ clock: () -> Date) {
        guard before.state == .missing || before.reasons.contains(.fileReplaced) else { return }
        // What was open about it in the inbox does not matter in the library.
        let lasting: [ReviewReason] = [.foundAtOldPlace, .bothCopiesFound, .moveFailed, .exclusiveMoveUnsupported]
        reasons = before.location.isInInbox ? [] : before.reasons.filter(lasting.contains)
        state = reasons.isEmpty ? .filed : .review
        if filedAt == nil { filedAt = clock() }
    }
}

struct LibraryComparison {
    private typealias File = LibraryFiles.File

    private enum Content {
        case same, different
        /// The size fits, but the content is only in iCloud, or the index does not know it.
        case probablySame
        /// It cannot be read now.
        case unreadable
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
    private var others: [UInt64: [Document]] = [:], othersBySize: [Int64: [Document]] = [:]
    private var folders: [Folder] = []
    /// The file ID of every document, as the index had it, and the other way round.
    private var knownIDs: [DocumentID: UInt64] = [:], owners: [UInt64: [DocumentID]] = [:]
    /// Where the last move of a missing document should have led, if it failed.
    private var failedMoves: [DocumentID: [Location]] = [:]

    private var disk: LibraryFiles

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
        disk = LibraryFiles(finder: finder, roots: roots, folders: [])
    }

    mutating func run() async throws -> ComparisonReport {
        try finder.checkRoots()
        try readIndex()
        var disk = LibraryFiles(finder: finder, roots: roots, folders: folders)
        try disk.search { found in documents.allSatisfy { isInPlace($0, found) } }
        self.disk = disk
        try await settleReplacedFilesInInbox()

        open = Set(documents.map(\.id))
        documentsBySize = Dictionary(grouping: documents, by: \.size)
        othersBySize = Dictionary(grouping: others.values.joined(), by: \.size)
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

    private func place(of location: Location) -> String? { disk.place(of: location) }
    private func place(of document: Document) -> String? { place(of: document.location) }

    private func openDocuments() -> [Document] { documents.filter { open.contains($0.id) } }

    // MARK: Disk

    private func isInPlace(_ document: Document, _ found: LibraryFiles) -> Bool {
        if found.file(of: document) != nil { return true }
        guard document.state == .missing else { return false }
        return found.byID[document.fileID] == nil
            && !failedMoves[document.id, default: []].contains { found.place(of: $0).flatMap { found.byPath[$0] } != nil }
            && !found.bySize[document.size, default: []].contains { owners[$0.entry.fileID] == nil }
    }

    /// The file with the ID of the document, somewhere in the library.
    private func fileElsewhere(of document: Document) -> File? {
        disk.byID[document.fileID]?.filter { $0.canBeFiled && !taken.contains($0.entry.fileID) }
            .min { ($0.path ?? "") < ($1.path ?? "") }
    }

    /// Something in the place of the document that could be a document, and has none yet.
    private func stranger(at location: Location) -> File? {
        guard let file = place(of: location).flatMap({ disk.byPath[$0] }), file.entry.kind != nil,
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

    /// True if this content belongs to another document, or if one without a file could have it.
    private mutating func isContentOfAnother(_ file: File, than document: Document) async throws -> Bool {
        // Nobody knows the content of this document, and the size fits. Unknown is not different, so only a
        // document that is certainly the one without its file comes first.
        let canBeItsOwn = document.sha256 == nil && document.size == file.entry.size
        for other in documentsBySize[file.entry.size, default: []] where other.id != document.id && !isGoneUnread(other) {
            let content = try await content(of: file, comparedTo: other), isOpen = open.contains(other.id)
            if content == .same ? isOpen || !canBeItsOwn : isOpen && !canBeItsOwn && content != .different { return true }
        }
        // Nobody looks for the files of those that are not compared. If one of them has no file anywhere, this
        // can be it: the user has moved it out of the inbox, and no scan has seen that yet.
        for other in othersBySize[file.entry.size, default: []] where isNowhere(other) {
            let content = try await content(of: file, comparedTo: other)
            if content == .same || !canBeItsOwn && content != .different { return true }
        }
        return false
    }

    /// Most often a scan that disappeared before anybody read it. Without its content, no later step can give it a
    /// file with another ID, so waiting for it would never end.
    private func isGoneUnread(_ document: Document) -> Bool {
        document.state == .missing && document.sha256 == nil && failedMoves[document.id, default: []].isEmpty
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
            guard let file = disk.file(of: document) else { continue }
            let hasSameSize = file.entry.size == document.size
            if hasSameSize, document.modified == nil || document.modified == file.entry.modified {
                // Nobody reads the whole library because of dates that were never stored.
                try await take(file, for: document, sha256: document.sha256.map(Optional.some))
                continue
            }
            // Perhaps edited in place. With its new content it can be recognized later.
            let sha256 = try await checksum(of: file)
            if sha256 != nil || (!hasSameSize && !file.entry.isLocal) {
                try await take(file, for: document, sha256: sha256)
            } else {
                // It can be read later.
                try await take(file, for: document)
                if document.state != .missing, !report.unchecked.contains(document.id) {
                    report.unchecked.append(document.id)
                }
            }
        }
    }

    private mutating func takeFilesWithIDAndContent() async throws {
        for document in openDocuments() {
            guard let file = fileElsewhere(of: document), try await content(of: file, comparedTo: document) == .same else { continue }
            try await take(file, for: document, sha256: document.sha256)
        }
    }

    private mutating func findThrownAwayFiles() async throws {
        for document in openDocuments() {
            guard let file = disk.byID[document.fileID]?.first(where: \.isThrownAway),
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
                try await take(file, for: document, sha256: document.sha256)
                break
            }
        }
    }

    private mutating func takeNewFilesInPlace() async throws {
        guard disk.isComplete else { return }
        for document in openDocuments() {
            guard document.state != .missing, !document.reasons.contains(.fileReplaced), !disk.isFolderUnsettled(document),
                  isNowhere(document), let file = stranger(at: document.location), !isIDOfAnother(file, than: document),
                  try await !isContentOfAnother(file, than: document)
            else { continue }
            let sha256 = try await checksum(of: file)
            // It can be read later, and then it may turn out to be another document.
            if file.entry.isLocal, sha256 == nil { continue }
            let isUnchanged = !file.entry.isLocal && file.entry.size == document.size
            try await take(file, for: document, sha256: isUnchanged ? nil : .some(sha256))
        }
    }

    private mutating func takeSameContentAnywhere() async throws {
        guard disk.isComplete else { return }
        for document in openDocuments() {
            // An ID that belongs to another document by now says nothing.
            if let file = fileElsewhere(of: document), try await !isContentOfAnother(file, than: document) { continue }
            if disk.moving.contains(document.fileID) || isScan(document) { continue }
            let name = place(of: document).flatMap { RelativePath($0)?.names.last }
            // The same name first, if there are several copies.
            let candidates = disk.bySize[document.size, default: []].filter { !taken.contains($0.entry.fileID) }
                .sorted { a, b in
                    let hasName = (a.path?.hasSuffix("/\(name ?? "")") == true, b.path?.hasSuffix("/\(name ?? "")") == true)
                    return hasName.0 == hasName.1 ? (a.path ?? "") < (b.path ?? "") : hasName.0
                }
            for file in candidates {
                guard try await content(of: file, comparedTo: document) == .same, try await !belongsToOthers(file) else { continue }
                try await take(file, for: document, sha256: document.sha256)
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
            guard content == .different else {
                try await take(file, for: document, sha256: content == .same ? .some(document.sha256) : nil)
                continue
            }
            let sha256 = try await checksum(of: file)
            if file.entry.isLocal, sha256 == nil { continue }
            try await take(file, for: document, sha256: sha256)
        }
    }

    /// `Recovery` calls a document missing if it cannot tell whose files are at both places of its last
    /// move. If there is one that nobody else has, the user can say if it is the document.
    private mutating func offerReplacedFiles() async throws {
        guard disk.isComplete else { return }
        for document in openDocuments() where isNowhere(document) {
            for location in failedMoves[document.id, default: []] {
                guard let file = stranger(at: location), !isIDOfAnother(file, than: document),
                      claimants(to: file, otherThan: document).isEmpty, try await !isContentOfAnother(file, than: document)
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
    private func isScan(_ document: Document) -> Bool { disk.byID[document.fileID]?.contains(where: \.isScan) == true }

    /// No file has the ID, not even one that the user has thrown away.
    private func isNowhere(_ document: Document) -> Bool {
        disk.byID[document.fileID] == nil && !disk.moving.contains(document.fileID)
    }

    /// True only if no file can be the document.
    private mutating func isGone(_ document: Document) async throws -> Bool {
        guard disk.isComplete, !disk.isFolderUnsettled(document), !disk.moving.contains(document.fileID), fileElsewhere(of: document) == nil
        else { return false }
        if thrownAway.contains(document.id) { return true }
        if let file = stranger(at: document.location), try await !isCertainlyOfOthers(file) { return false }
        for file in disk.bySize[document.size, default: []] where !taken.contains(file.entry.fileID) {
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
    /// - Parameter sha256: Of the file as it is now, with `nil` inside if only iCloud has the content.
    ///   `nil` if nobody has looked at it.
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
            found.modified = sha256 == nil ? nil : file.entry.modified
        }
        found.fileIsFound(since: document, clock)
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
        return roots.location(of: file.entry.url, folders: disk.settledFolders) ?? document.location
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
            _ = try await save(found, insteadOf: document, File(
                entry: item, path: nil, isHidden: false, isInInbox: true, isScan: true, isThrownAway: false))
        }
    }
}
