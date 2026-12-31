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

    private enum Finding {
        case atNewPlace
        /// The move with this number and all newer ones are lost.
        case atOldPlace(Int, FileEntry)
        /// At neither. If a folder around it has a wrong path in the index, that can change.
        case unclear
    }

    // MARK: Folders

    /// Folders come before documents, whose places depend on them.
    ///
    /// - Parameter entries: Renames, newest first.
    /// - Returns: False if at least one folder has to wait for the next run.
    func checkFolders(_ entries: [JournalEntry], _ report: inout RecoveryReport) async -> Bool {
        // Again after each success: a folder can wait for the one around it, or for another one
        // to give its old path back.
        var waiting = groups(of: entries), hasProblem = false, hasProgress = true
        while hasProgress, !waiting.isEmpty {
            var unclear: [[JournalEntry]] = []
            hasProblem = false
            for renames in waiting {
                guard let isSettled = await report.attempt({ outcomes in try settleFolder(renames, &outcomes) }) else {
                    hasProblem = true
                    unclear.append(renames)
                    continue
                }
                if !isSettled { unclear.append(renames) }
            }
            hasProgress = unclear.count < waiting.count
            waiting = unclear
        }
        if hasProblem { return false }
        for renames in waiting {
            if await report.attempt({ _ in try giveUp(renames) }) == nil { hasProblem = true }
        }
        return !hasProblem
    }

    /// - Parameter renames: Of one folder, newest first.
    /// - Returns: False if the folder is at neither place.
    private func settleFolder(_ renames: [JournalEntry], _ outcomes: inout [RecoveryOutcome]) throws -> Bool {
        let folders = try store.folders(), newest = renames[0]
        guard var folder = folders.first(where: { $0.id == newest.folderID }), let path = RelativePath(folder.path)
        else { return false }
        let later = try store.entries(after: newest.sequence).contains {
            $0.documentID == nil && $0.folderID == folder.id && $0.state == .done
        }
        if later {
            // It started where these ended.
            try close(renames)
            return true
        }
        // A rename changes only the last name. The folder around it can have another one by now.
        let oldPaths = renames.map { rename -> RelativePath? in
            guard case .library(let source) = rename.source, let name = RelativePath(source)?.names.last else { return nil }
            return path.parent.appending(name: name)
        }
        let finding = try find(
            renames, at: oldPaths.map { $0?.url(in: roots.library) }, orAt: path.url(in: roots.library)
        ) { item in folders.contains { $0.id != folder.id && $0.fileID == item.fileID } }
        switch finding {
        case .atNewPlace:
            try close(renames)
        case .atOldPlace(let number, let item):
            guard let old = oldPaths[number], !folders.contains(where: { other in
                other.id != folder.id && other.path.lowercased() == old.text.lowercased()
            }) else { return false }
            folder.path = old.text
            folder.fileID = item.fileID
            try store.finishCheck(
                of: renames.map(\.id), notMoved: renames[...number].map(\.id), document: nil, folder: folder)
            outcomes.append(.foundAtOldPlace(renames[number].id))
        case .unclear:
            return false
        }
        return true
    }

    // MARK: Documents

    /// - Parameters:
    ///   - entries: Moves, newest first.
    ///   - foldersAreKnown: What `checkFolders` returned.
    func checkDocuments(_ entries: [JournalEntry], foldersAreKnown: Bool, _ report: inout RecoveryReport) async {
        guard let oldest = entries.last,
              let newer = await report.attempt({ _ in try store.entries(after: oldest.sequence) })
        else { return }
        let renames = newer.filter { $0.documentID == nil }
        for moves in groups(of: entries) {
            _ = await report.attempt { outcomes in
                try await settleDocument(moves, renames, foldersAreKnown: foldersAreKnown, &outcomes)
            }
        }
    }

    /// - Parameter moves: Of one document, newest first.
    private func settleDocument(
        _ moves: [JournalEntry], _ renames: [JournalEntry], foldersAreKnown: Bool, _ outcomes: inout [RecoveryOutcome]
    ) async throws {
        guard let id = moves[0].documentID, var document = try store.document(id) else { return }
        // Until that is settled, nobody knows where the document should be.
        try await filer.requireNothingUnfinished(for: id)
        if let last = try store.journal(for: id).first(where: { $0.state == .done }), last.id != moves[0].id {
            // It started where these ended.
            return try close(moves)
        }
        let folders = try store.folders()
        let oldPlaces = moves.map { move in
            FolderRenames(renames.filter { $0.sequence > move.sequence }).currentLocation(of: move.source, folders)
        }
        let finding = try find(
            moves, at: oldPlaces.map { roots.url(for: $0, folders: folders) }, orAt: roots.url(for: document.location, folders: folders)
        ) { item in try store.document(fileID: item.fileID).map { $0.id != id } ?? false }
        switch finding {
        case .atNewPlace:
            try close(moves)
        case .atOldPlace(let number, let file):
            document.place(at: roots.location(of: file.url, folders: folders) ?? oldPlaces[number])
            document.sha256 = try await finder.currentChecksum(of: file, moves[number])
            document.fileID = file.fileID
            document.size = file.size
            document.state = .review
            document.reasons = [.foundAtOldPlace]
            try store.finishCheck(
                of: moves.map(\.id), notMoved: moves[...number].map(\.id), document: document, folder: nil)
            outcomes.append(.foundAtOldPlace(moves[number].id))
        case .unclear:
            // Otherwise a folder around it can have a wrong path in the index.
            if foldersAreKnown { try giveUp(moves) }
        }
    }

    // MARK: Looking

    /// - Parameters:
    ///   - moves: Of one item, newest first.
    ///   - oldPlaces: Where the source of each one is now.
    ///   - newPlace: Where the index says.
    ///   - isKnown: True for an item that is certainly another document or folder of the index.
    /// - Throws: If something cannot be read that could change the answer.
    private func find(
        _ moves: [JournalEntry], at oldPlaces: [URL?], orAt newPlace: URL?, isKnown: (FileEntry) throws -> Bool
    ) throws -> Finding {
        let isDirectory = moves[0].documentID == nil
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
            } else if try !isKnown(item) {
                // An app may have replaced the file when it saved it.
                return .unclear
            }
        }
        for (number, place) in oldPlaces.enumerated() {
            guard let place, let item = try finder.entry(at: place), item.fileID == moves[number].fileID,
                  item.isDirectory == isDirectory,
                  try finder.names(of: item, beside: place).contains(finder.composedName(place))
            else { continue }
            return .atOldPlace(number, item)
        }
        return .unclear
    }

    /// The item is at neither place, so it was not a power failure. Whatever happened, the
    /// comparison of index and library has to deal with it.
    private func giveUp(_ moves: [JournalEntry]) throws {
        // Without the disk, everything would look like this.
        try finder.checkRoots()
        try close(moves)
    }

    /// Ends the check without a change.
    private func close(_ moves: [JournalEntry]) throws {
        try store.finishCheck(of: moves.map(\.id), notMoved: [], document: nil, folder: nil)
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
}
