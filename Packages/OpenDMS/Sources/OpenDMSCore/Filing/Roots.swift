import Foundation

/// The two folders the user chose. Translates between locations and file URLs.
///
/// Works on names only and never asks the file system.
public struct Roots: Sendable {
    public let library, inbox: URL

    public init(library: URL, inbox: URL) {
        self.library = library
        self.inbox = inbox
    }

    /// `nil` for an unknown folder and for a path that is not plainly below its root, for
    /// example one with `..`.
    public func url(for location: Location, folders: [Folder]) -> URL? {
        if case .inbox(let name) = location {
            guard let path = RelativePath(name), path.names.count == 1 else { return nil }
            return path.url(in: inbox)
        }
        return RelativePath(of: location, folders: folders)?.url(in: library)
    }

    /// Names are composed. The longest configured folder around the item wins. `nil` for
    /// everything outside library and inbox, for the two folders themselves, and for subfolders of the
    /// inbox with everything in them, wherever the inbox is.
    public func location(of url: URL, folders: [Folder]) -> Location? {
        guard let path = RelativePath(absolute: url) else { return nil }
        if let inbox = RelativePath(absolute: inbox), let name = path.rest(after: inbox) {
            return name.names.count == 1 ? .inbox(name: name.text) : nil
        }
        guard let library = RelativePath(absolute: library), let path = path.rest(after: library), !path.names.isEmpty
        else { return nil }
        let around = folders.compactMap { folder in
            RelativePath(folder.path).flatMap { path.rest(after: $0) }.map { (folder: folder, rest: $0) }
        }
        // Of two folders with the same path, one was taken out of the list.
        let closest = around.min {
            ($0.rest.names.count, $0.folder.isActive ? 0 : 1) < ($1.rest.names.count, $1.folder.isActive ? 0 : 1)
        }
        guard let closest, !closest.rest.names.isEmpty else { return .library(path: path.text) }
        return .folder(closest.folder.id, path: closest.rest.text)
    }

    /// Throws `.notFound` if library or inbox is not there, for example on a disk that is not
    /// connected. Otherwise every document would look as if it were missing.
    func check(in files: any FileStore) throws {
        for root in [library, inbox] {
            guard try files.entry(at: root)?.isDirectory == true else { throw FileStoreError.notFound }
        }
    }

    /// True if the inbox is this folder or somewhere below it.
    func inboxIsInside(_ path: RelativePath) -> Bool {
        guard let library = RelativePath(absolute: library), let inbox = RelativePath(absolute: inbox)?.rest(after: library)
        else { return false }
        // Most volumes do not distinguish upper and lower case.
        return inbox.names.map { $0.lowercased() }.starts(with: path.names.map { $0.lowercased() })
    }

    /// True if this is the inbox or something in it.
    func isInInbox(_ path: RelativePath) -> Bool {
        guard let library = RelativePath(absolute: library), let inbox = RelativePath(absolute: inbox)?.rest(after: library)
        else { return false }
        return path.lowercased.rest(after: inbox.lowercased) != nil
    }
}

extension Location {
    var isInInbox: Bool {
        if case .inbox = self { true } else { false }
    }
}

/// What else changes in the index when a configured folder gets another path.
public struct FolderPathChange: Sendable {
    private let folder: Folder
    private let folders: [Folder]
    private let old, new: RelativePath

    /// - Parameters:
    ///   - folder: With its new path.
    ///   - folders: All folders with their old paths.
    /// - Returns: `nil` if the path stays the same.
    public init?(of folder: Folder, in folders: [Folder]) {
        guard let before = folders.first(where: { $0.id == folder.id }),
              let old = RelativePath(before.path), let new = RelativePath(folder.path), old != new
        else { return nil }
        self.folder = folder
        self.folders = folders
        self.old = old
        self.new = new
    }

    /// Other configured folders at or below the old path, with their new paths.
    public var movedFolders: [Folder] {
        folders.compactMap { other in
            guard other.id != folder.id, let rest = RelativePath(other.path)?.rest(after: old) else { return nil }
            var moved = other
            moved.path = new.appending(rest).text
            return moved
        }
    }

    /// The new location of an item that is inside the folder but was not described that
    /// way, for example because the folder was configured later. `nil` if the old location
    /// stays valid.
    public func location(replacing location: Location) -> Location? {
        if case .folder(let id, _) = location, let other = folders.first(where: { $0.id == id }),
           RelativePath(other.path)?.rest(after: old) != nil { return nil }
        guard let rest = RelativePath(of: location, folders: folders)?.rest(after: old), !rest.names.isEmpty
        else { return nil }
        return .folder(folder.id, path: rest.text)
    }
}

extension [Folder] {
    /// In the order for `Store.finishCheck`: one that was inside another one comes before it.
    ///
    /// - Parameter folders: All folders with their old paths.
    func innermostFirst(in folders: [Folder]) -> [Folder] {
        func depth(_ folder: Folder) -> Int {
            folders.first { $0.id == folder.id }.flatMap { RelativePath($0.path) }?.names.count ?? 0
        }
        return sorted { depth($0) > depth($1) }
    }
}

/// The folder renames since some point in time.
struct FolderRenames: Sendable {
    /// Oldest first.
    private let steps: [(old: RelativePath, new: RelativePath)]

    /// - Parameter entries: Newest first. Only renames that happened count, and the undo of
    ///   one is a rename as well.
    init(_ entries: [JournalEntry]) {
        steps = entries.reversed().compactMap { entry in
            guard entry.documentID == nil, entry.state == .done, case .library(let source) = entry.source,
                  case .library(let target) = entry.target, let old = RelativePath(source), let new = RelativePath(target)
            else { return nil }
            return (old, new)
        }
    }

    /// Where something is now that had this location before the renames.
    func currentLocation(of location: Location, _ folders: [Folder]) -> Location {
        switch location {
        case .inbox:
            return location
        case .library(let text):
            guard var path = RelativePath(text) else { return location }
            for step in steps {
                if let rest = path.rest(after: step.old) { path = step.new.appending(rest) }
            }
            return .library(path: path.text)
        case .folder(let id, let text):
            guard var path = RelativePath(text), var outer = folders.first(where: { $0.id == id }).flatMap({ RelativePath($0.path) })
            else { return location }
            // The folder itself is known by its ID, so only renames inside it matter. They
            // contain the path that it had at the time, which follows from the one it has now.
            var inside: [(old: RelativePath, new: RelativePath)] = []
            for step in steps.reversed() {
                if let rest = outer.rest(after: step.new) {
                    outer = step.old.appending(rest)
                } else if let old = step.old.rest(after: outer), let new = step.new.rest(after: outer) {
                    inside.append((old, new))
                }
            }
            for step in inside.reversed() {
                if let rest = path.rest(after: step.old) { path = step.new.appending(rest) }
            }
            return .folder(id, path: path.text)
        }
    }
}

/// Names below some folder. Every name is safe to append: none can lead somewhere else.
struct RelativePath: Equatable, Sendable {
    /// In composed Unicode.
    let names: [String]

    var text: String { names.joined(separator: "/") }
    var parent: RelativePath { RelativePath(names: names.dropLast()) }
    /// For comparisons. Most volumes do not distinguish upper and lower case.
    var lowercased: RelativePath { RelativePath(names: names.map { $0.lowercased() }) }

    private init(names: some Sequence<String>) { self.names = Array(names) }

    /// `nil` if a name is empty, `.` or `..`, or contains a null character.
    init?(_ path: String) {
        // Scalars, because a slash with a combining mark is one character that is not "/".
        let names = path.precomposedStringWithCanonicalMapping.unicodeScalars
            .split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
        guard names.allSatisfy(Self.isSafe) else { return nil }
        self.init(names: names)
    }

    /// Below the library. `nil` for the inbox, which can be somewhere else.
    init?(of location: Location, folders: [Folder]) {
        switch location {
        case .inbox: return nil
        case .library(let path): self.init(path)
        case .folder(let id, let path):
            guard let folder = folders.first(where: { $0.id == id }), let outer = RelativePath(folder.path),
                  let inner = RelativePath(path)
            else { return nil }
            self = outer.appending(inner)
        }
    }

    /// Below the root of the file system.
    init?(absolute url: URL) {
        guard url.isFileURL else { return nil }
        let names = url.absoluteURL.path(percentEncoded: false).precomposedStringWithCanonicalMapping.unicodeScalars
            .split(separator: "/").map { String($0) }
        guard names.allSatisfy(Self.isSafe) else { return nil }
        self.init(names: names)
    }

    private static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains("\0")
    }

    func prefix(_ count: Int) -> RelativePath { RelativePath(names: names.prefix(count)) }

    /// - Parameter name: One safe name.
    func appending(name: String) -> RelativePath {
        RelativePath(names: names + [name.precomposedStringWithCanonicalMapping])
    }

    func appending(_ other: RelativePath) -> RelativePath { RelativePath(names: names + other.names) }

    /// `nil` if this is neither the outer path nor below it.
    func rest(after outer: RelativePath) -> RelativePath? {
        names.starts(with: outer.names) ? RelativePath(names: names.dropFirst(outer.names.count)) : nil
    }

    func url(in root: URL) -> URL {
        names.reduce(root) { $0.appending(path: $1, directoryHint: .notDirectory) }
    }
}
