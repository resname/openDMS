import Foundation

/// Looks once at every finished move after the Mac was started again.
///
/// `Filer` puts a move on the disk before its entry becomes `done`. That is not guaranteed, so
/// after a power failure an entry can say `done` while the item is at its old place. Then this
/// corrects journal and index. It moves nothing. If the user has put a file back to exactly its
/// old place by hand, that looks the same, and the result is right as well.
///
/// Only inside `Filer.exclusively`.
struct FinishedMoveCheck: Sendable {
    let store: any Store
    let roots: Roots
    let filer: Filer
    let finder: FileFinder

    /// Folders that could not be checked now. The next run can give them other paths, and with
    /// them everything inside.
    struct UncheckedFolders {
        var ids: [FolderID] = []

        func contain(_ location: Location, _ folders: [Folder]) -> Bool {
            guard let path = RelativePath(of: location, folders: folders) else { return false }
            return folders.contains { folder in
                ids.contains(folder.id) && RelativePath(folder.path).flatMap { path.rest(after: $0) } != nil
            }
        }
    }

    private enum Finding {
        case atNewPlace
        /// The move with this number and all newer ones are lost. Something else can be at the
        /// new place.
        case atOldPlace(Int, FileEntry, atNewPlace: FileEntry?)
        /// At neither. If a folder around it has a wrong path in the index, that can change.
        case unclear
    }

    // MARK: Folders

    /// A folder that is at an old place.
    private struct LostRename {
        /// Of this folder, newest first.
        let renames: [JournalEntry]
        /// This one and all newer ones are lost.
        let number: Int
        /// With the path and the file ID that it really has.
        let folder: Folder
        let wrongPath, path: RelativePath
    }

    /// Folders come before documents, whose places depend on them.
    ///
    /// - Parameters:
    ///   - entries: Renames, newest first.
    ///   - interrupted: Folders with a planned rename that is settled afterwards. While there are
    ///     any, what is unclear stays noted.
    func checkFolders(
        _ entries: [JournalEntry], interrupted: Set<UUID?> = [], _ report: inout RecoveryReport
    ) async -> UncheckedFolders {
        var waiting = groups(of: entries), arrived: [JournalEntry] = [], unchecked = UncheckedFolders()
        var hasCorrected = true
        // Again after each correction: a folder can wait for the one around it.
        while hasCorrected, !waiting.isEmpty {
            var unclear: [[JournalEntry]] = [], lost: [LostRename] = []
            unchecked = UncheckedFolders()
            for renames in waiting {
                switch await report.attempt({ _ in try findFolder(renames) }) {
                case .atNewPlace: arrived += renames
                case .atOldPlace(let rename): lost.append(rename)
                case .unclear: unclear.append(renames)
                case nil:
                    unclear.append(renames)
                    unchecked.ids += renames.prefix(1).compactMap(\.folderID)
                }
            }
            let corrected = await report.attempt { outcomes in try correct(lost, interrupted, &outcomes) }
            if corrected == nil { unchecked.ids += lost.map(\.folder.id) }
            hasCorrected = corrected?.isEmpty == false
            waiting = unclear + lost.map(\.renames).filter { corrected?.contains($0[0].id) != true }
        }
        var gone: [JournalEntry] = []
        if interrupted.isEmpty, let folders = await report.attempt({ _ in try store.folders() }) {
            gone = waiting.flatMap { $0 }.filter { entry in
                !folders.contains { $0.id == entry.folderID && unchecked.contain(.library(path: $0.path), folders) }
            }
        }
        if await !close(arrived, gone: gone, &report) { unchecked.ids += gone.compactMap(\.folderID) }
        return unchecked
    }

    private enum FolderFinding {
        case atNewPlace, atOldPlace(LostRename), unclear
    }

    /// - Parameter renames: Of one folder, newest first.
    private func findFolder(_ renames: [JournalEntry]) throws -> FolderFinding {
        let newest = renames[0]
        guard var folder = try store.folders().first(where: { $0.id == newest.folderID }),
              let path = RelativePath(folder.path)
        else { return .unclear }
        let later = try store.entries(after: newest.sequence).contains {
            $0.documentID == nil && $0.folderID == folder.id && $0.state == .done
        }
        // It started where these ended.
        if later { return .atNewPlace }
        // A rename changes only the last name. The folder around it can have another one by now.
        let oldPaths = renames.map { $0.source.lastName.map { path.parent.appending(name: $0) } }
        let places = oldPaths.map { $0?.url(in: roots.library) }
        switch try find(renames, at: places, orAt: path.url(in: roots.library)) {
        case .atNewPlace: return .atNewPlace
        case .unclear: return .unclear
        case .atOldPlace(let number, let item, _):
            guard let old = oldPaths[number] else { return .unclear }
            folder.path = old.text
            folder.fileID = item.fileID
            return .atOldPlace(LostRename(renames: renames, number: number, folder: folder, wrongPath: path, path: old))
        }
    }

    /// Gives folders their real paths, all in one step, because each can have the path that
    /// another one needs.
    ///
    /// - Returns: The newest rename of each corrected folder. What is inside one of them is looked
    ///   at again afterwards.
    private func correct(
        _ lost: [LostRename], _ interrupted: Set<UUID?>, _ outcomes: inout [RecoveryOutcome]
    ) throws -> Set<JournalID> {
        let folders = try store.folders()
        let outer = lost.filter { inner in
            !lost.contains { inner.wrongPath.rest(after: $0.wrongPath)?.names.isEmpty == false }
        }
        let displaced = try displacedFolders(by: outer, folders)
        // Its interrupted rename says where it is.
        if displaced.contains(where: { !$0.isActive && interrupted.contains($0.id.rawValue) }) { return [] }
        guard !outer.isEmpty else { return [] }

        func depth(_ folder: Folder) -> Int {
            folders.first { $0.id == folder.id }.flatMap { RelativePath($0.path) }?.names.count ?? 0
        }
        try store.finishCheck(
            of: outer.flatMap { $0.renames.map(\.id) }, notMoved: outer.flatMap { $0.renames[...$0.number].map(\.id) },
            document: nil, folders: (outer.map(\.folder) + displaced).sorted { depth($0) > depth($1) })
        outcomes += outer.map { .foundAtOldPlace($0.renames[$0.number].id) }
        outcomes += folders.filter { old in old.isActive && displaced.contains { $0.id == old.id && !$0.isActive } }
            .map { .folderNotFound($0.id, path: $0.path) }
        return Set(outer.map { $0.renames[0].id })
    }

    /// The disk shows whose directory is at a path. Other folders that the index has there, or
    /// inside, get the path at which their own directory is. Without one, they leave the list and
    /// have no path, because two folders with one path would mix up their documents.
    ///
    /// - Throws: If the search is not complete.
    private func displacedFolders(by lost: [LostRename], _ folders: [Folder]) throws -> [Folder] {
        var certain = Dictionary(uniqueKeysWithValues: lost.map { ($0.folder.id, $0.path) }), displaced: [Folder] = []
        // Where they would be, and the folder that takes them along.
        var others = folders.compactMap { folder -> (folder: Folder, path: RelativePath, outer: FolderID?)? in
            guard certain[folder.id] == nil, let path = RelativePath(folder.path) else { return nil }
            for rename in lost {
                guard let rest = path.rest(after: rename.wrongPath) else { continue }
                return (folder, rename.path.appending(rest), rename.folder.id)
            }
            return (folder, path, nil)
        }
        func isDisplaced(_ path: RelativePath, _ outer: FolderID?) -> Bool {
            lost.contains { $0.folder.id != outer && path.lowercased.rest(after: $0.path.lowercased) != nil }
                || certain.contains { $0.key != outer && $0.value.lowercased == path.lowercased }
        }
        while let index = others.firstIndex(where: { isDisplaced($0.path, $0.outer) }) {
            var folder = others.remove(at: index).folder
            if folder.isActive, let id = folder.fileID, let path = try finder.path(ofFolderWithID: id),
               !certain.values.contains(path) {
                folder.path = path.text
                certain[folder.id] = path
            } else {
                folder.path = ""
                folder.isActive = false
            }
            displaced.append(folder)
        }
        return displaced
    }

    // MARK: Documents

    /// - Parameters:
    ///   - entries: Moves, newest first.
    ///   - unchecked: What `checkFolders` returned.
    func checkDocuments(_ entries: [JournalEntry], _ unchecked: UncheckedFolders, _ report: inout RecoveryReport) async {
        guard let oldest = entries.last,
              let newer = await report.attempt({ _ in try store.entries(after: oldest.sequence) })
        else { return }
        let renames = newer.filter { $0.documentID == nil }
        var arrived: [JournalEntry] = [], unclear: [JournalEntry] = []
        for moves in groups(of: entries) {
            switch await report.attempt({ outcomes in try await checkDocument(moves, renames, &outcomes) }) {
            case .atNewPlace: arrived += moves
            case .unclear: unclear += moves
            case .atOldPlace, nil: break
            }
        }
        // Otherwise a folder around a document can have a wrong path in the index.
        _ = await close(arrived, gone: unchecked.ids.isEmpty ? unclear : [], &report)
    }

    /// Corrects a document that is at an old place.
    ///
    /// - Parameter moves: Of one document, newest first.
    private func checkDocument(
        _ moves: [JournalEntry], _ renames: [JournalEntry], _ outcomes: inout [RecoveryOutcome]
    ) async throws -> Finding {
        guard let id = moves[0].documentID, let location = try store.document(id)?.location else { return .unclear }
        // Until that is settled, nobody knows where the document should be.
        try await filer.requireNothingUnfinished(for: id)
        // A later move started where these ended.
        if let last = try store.journal(for: id).first(where: { $0.state == .done }), last.id != moves[0].id {
            return .atNewPlace
        }
        let folders = try store.folders()
        let oldPlaces = moves.map { move in
            FolderRenames(renames.filter { $0.sequence > move.sequence }).currentLocation(of: move.source, folders)
        }
        let finding = try find(
            moves, at: oldPlaces.map { roots.url(for: $0, folders: folders) },
            orAt: roots.url(for: location, folders: folders))
        guard case .atOldPlace(let number, let file, let other) = finding else { return finding }
        // The file of another document could only come here because this one had left.
        var hasStranger = false
        if let other { hasStranger = try store.document(fileID: other.fileID).map { $0.id == id } ?? true }
        let sha256 = try await finder.currentChecksum(of: file, moves[number])
        // That took time, and something else may have been saved.
        guard var document = try store.document(id) else { return .unclear }
        document.place(at: roots.location(of: file.url, folders: folders) ?? oldPlaces[number])
        document.sha256 = sha256
        document.fileID = file.fileID
        document.size = file.size
        document.state = .review
        document.reasons = hasStranger ? [.foundAtOldPlace, .bothCopiesFound] : [.foundAtOldPlace]
        try store.finishCheck(
            of: moves.map(\.id), notMoved: moves[...number].map(\.id), document: document, folders: [])
        outcomes.append(.foundAtOldPlace(moves[number].id))
        return finding
    }

    // MARK: Looking

    /// - Parameters:
    ///   - moves: Of one item, newest first.
    ///   - oldPlaces: Where the source of each one is now.
    ///   - newPlace: Where the index says.
    /// - Throws: If something cannot be read that could change the answer.
    private func find(_ moves: [JournalEntry], at oldPlaces: [URL?], orAt newPlace: URL?) throws -> Finding {
        let isDirectory = moves[0].documentID == nil
        var other: FileEntry?
        if let newPlace, let item = try finder.entry(at: newPlace) {
            if item.fileID == moves[0].fileID, item.isDirectory == isDirectory {
                // Reading the names takes time, and they matter only if a move changed the case.
                let text = newPlace.path(percentEncoded: false).lowercased()
                let isAmbiguous = oldPlaces.contains {
                    $0 != newPlace && $0?.path(percentEncoded: false).lowercased() == text
                }
                if try !isAmbiguous || finder.names(of: item, beside: newPlace).contains(finder.composedName(newPlace)) {
                    return .atNewPlace
                }
            } else {
                other = item
            }
        }
        for (number, place) in oldPlaces.enumerated() {
            guard let place, let item = try finder.entry(at: place), item.fileID == moves[number].fileID,
                  item.isDirectory == isDirectory,
                  try finder.names(of: item, beside: place).contains(finder.composedName(place))
            else { continue }
            return .atOldPlace(number, item, atNewPlace: other)
        }
        return .unclear
    }

    /// Ends the check of all these moves without a change, in one step, because the store waits
    /// for the disk every time.
    ///
    /// - Parameter gone: Their items are at neither place, so it was not a power failure. Whatever
    ///   happened, the comparison of index and library has to deal with it.
    /// - Returns: False after a problem.
    private func close(_ arrived: [JournalEntry], gone: [JournalEntry], _ report: inout RecoveryReport) async -> Bool {
        var closed = arrived, isComplete = true
        if !gone.isEmpty {
            // Without the disk, everything would look like this.
            if await report.attempt({ _ in try finder.checkRoots() }) == nil { isComplete = false } else { closed += gone }
        }
        guard !closed.isEmpty else { return isComplete }
        let isClosed: Void? = await report.attempt { _ in
            try store.finishCheck(of: closed.map(\.id), notMoved: [], document: nil, folders: [])
        }
        return isComplete && isClosed != nil
    }

    /// One group for each document or folder, in the order of their newest entries.
    private func groups(of entries: [JournalEntry]) -> [[JournalEntry]] {
        var groups: [[JournalEntry]] = [], numbers: [UUID?: Int] = [:]
        for entry in entries {
            if let number = numbers[entry.itemID] {
                groups[number].append(entry)
            } else {
                numbers[entry.itemID] = groups.count
                groups.append([entry])
            }
        }
        return groups
    }
}

extension JournalEntry {
    /// Of the document or the folder.
    var itemID: UUID? { documentID?.rawValue ?? folderID?.rawValue }

    /// An interrupted folder rename as it would be now. The folder around it can have another path
    /// than at that time, but a rename changes only the last name.
    func inCurrentFolder(_ folders: [Folder]) -> JournalEntry {
        guard documentID == nil, let folder = folders.first(where: { $0.id == folderID }),
              let parent = RelativePath(folder.path)?.parent, let old = source.lastName, let new = target.lastName
        else { return self }
        var entry = self
        entry.source = .library(path: parent.appending(name: old).text)
        entry.target = .library(path: parent.appending(name: new).text)
        return entry
    }
}

extension Location {
    /// `nil` if it is not in the library, or not plainly.
    fileprivate var lastName: String? {
        guard case .library(let path) = self else { return nil }
        return RelativePath(path)?.names.last
    }
}
