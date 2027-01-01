import Foundation

/// What is in library and inbox, and where the folders of the index are in it.
struct LibraryFiles {
    struct File {
        let entry: FileEntry
        /// Below the library. `nil` in an inbox that is somewhere else.
        let path: String?
        let isHidden, isInInbox: Bool
        /// The scanner of the inbox finds it.
        let isScan: Bool
        /// Nobody looks there for anything, see `FileFinder.isHidden`.
        let isThrownAway: Bool

        /// Nobody would look for a filed document in the trash or in the inbox.
        var canBeFiled: Bool { !isHidden && !isInInbox && path != nil }
    }

    private struct FolderPlace {
        /// Where its own directory is, also if the index does not know that yet.
        let path: RelativePath?
        /// `FolderService` or the user still has to say where the folder is.
        let isUnsettled: Bool
    }

    private let roots: Roots
    private let finder: FileFinder
    /// As the index has them.
    private let folders: [Folder]

    private(set) var byID: [UInt64: [File]] = [:]
    private(set) var byPath: [String: File] = [:]
    /// Only what can be a document of the library.
    private(set) var bySize: [Int64: [File]] = [:]
    private var folderPlaces: [FolderID: FolderPlace] = [:]
    private(set) var settledFolders: [Folder] = []
    /// Library and inbox were searched completely, twice.
    private(set) var isComplete = false
    /// File IDs that an earlier search has found, and the last one has not.
    private(set) var moving: Set<UInt64> = []

    init(finder: FileFinder, roots: Roots, folders: [Folder]) {
        self.finder = finder
        self.roots = roots
        self.folders = folders
    }

    /// Once if everything is where the index says. Otherwise until two searches were complete, see
    /// `FileFinder.file(withID:)`.
    ///
    /// - Parameter isEverythingInPlace: Asked after each search, about what it has found.
    mutating func search(until isEverythingInPlace: (Self) -> Bool) throws {
        var completeSearches = 0, seen: Set<UInt64> = []
        for _ in 1...FileFinder.maximumSearches {
            let (found, problem) = try finder.search { try Task.checkCancellation() }
            take(found)
            seen.formUnion(byID.keys)
            if problem == nil { completeSearches += 1 }
            if let problem, problem != FileFinder.changed { break }
            if completeSearches == 2 || isEverythingInPlace(self) { break }
        }
        isComplete = completeSearches == 2
        moving = seen.subtracting(byID.keys)
    }

    private mutating func take(_ found: [(item: FileEntry, isHidden: Bool)]) {
        (byID, byPath, bySize) = ([:], [:], [:])
        let library = RelativePath(absolute: roots.library)
        var directories: [(fileID: UInt64, path: RelativePath)] = []
        for (item, isHidden) in found {
            let path = library.flatMap { RelativePath(absolute: item.url)?.rest(after: $0) }
            let isInInbox = path.map(roots.isInInbox) ?? true
            if item.isDirectory {
                if let path, !isHidden, !isInInbox { directories.append((item.fileID, path)) }
                continue
            }
            let isScan = isInInbox && !isHidden && roots.location(of: item.url, folders: [])?.isInInbox == true
            let file = File(
                entry: item, path: path?.text, isHidden: isHidden, isInInbox: isInInbox, isScan: isScan,
                isThrownAway: isHidden || finder.isHidden(item))
            byID[item.fileID, default: []].append(file)
            if let path { byPath[path.text] = file }
            if file.canBeFiled, item.kind != nil { bySize[item.size, default: []].append(file) }
        }
        takeFolders(directories)
    }

    private mutating func takeFolders(_ directories: [(fileID: UInt64, path: RelativePath)]) {
        let pathsByID = Dictionary(directories.map { ($0.fileID, $0.path) }) { first, _ in first }
        let idsByPath = Dictionary(directories.map { ($0.path.text, $0.fileID) }) { first, _ in first }
        settledFolders = folders.filter { folder in
            guard let id = idsByPath[folder.path] else { return false }
            return folder.fileID == nil || folder.fileID == id
        }
        func isUnsettled(_ folder: Folder) -> Bool {
            // Nobody asks about one that the user has removed.
            guard folder.isActive || folder.lostPath != nil, !settledFolders.contains(where: { $0.id == folder.id }) else { return false }
            return folder.lostPath != nil || idsByPath[folder.path] != nil || folder.fileID.flatMap { pathsByID[$0] } != nil
        }
        let unsettled = folders.filter(isUnsettled)
        folderPlaces = Dictionary(uniqueKeysWithValues: folders.map { folder in
            let path = RelativePath(folder.path)
            let isInside = path.map { path in
                unsettled.contains { RelativePath($0.path).flatMap { path.rest(after: $0) } != nil }
            } ?? false
            let isUnsettled = isUnsettled(folder) || (isInside && !settledFolders.contains { $0.id == folder.id })
            let own = isUnsettled ? folder.fileID.flatMap { pathsByID[$0] } : nil
            return (folder.id, FolderPlace(path: own ?? path, isUnsettled: isUnsettled))
        })
    }

    /// Where the file should be. `nil` in the inbox, and if nobody knows where the folder is.
    func place(of location: Location) -> String? {
        switch location {
        case .inbox: nil
        case .library(let path): RelativePath(path)?.text
        case .folder(let id, let path): RelativePath(path).flatMap { path in folderPlaces[id]?.path?.appending(path).text }
        }
    }

    /// The file with the ID of the document, exactly where it should be.
    func file(of document: Document) -> File? {
        place(of: document.location).flatMap { place in byID[document.fileID]?.first { $0.path == place } }
    }

    func isFolderUnsettled(_ document: Document) -> Bool {
        guard case .folder(let id, _) = document.location else { return false }
        return folderPlaces[id]?.isUnsettled == true
    }
}
