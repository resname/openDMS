import CryptoKit
import Foundation
import GRDB

/// An item that existed before the first operation. The list of all of them is written to
/// the disk before anything moves.
struct Original: Codable {
    enum Place: Codable {
        /// Moves with its document.
        case document(id: String, inboxName: String)
        /// Belongs to nobody and must stay in its folder, whatever that is called.
        case folder(id: String, path: String)
        /// Relative to the test folder. Must never move.
        case fixed(path: String)
    }
    let place: Place
    let content: DiskItem.Content
    /// A move changes neither of them. A copy, or a file that was written again, has others.
    let fileID: UInt64
    let modified: Int64
}

/// What the directory says about one item, and the checksum of its content.
struct DiskItem {
    enum Content: Codable, Hashable { case file(sha256: String), link(to: String), directory }

    let content: Content
    let fileID: UInt64
    let size: Int64
    /// In nanoseconds.
    let modified: Int64

    init(at path: String) throws {
        var status = stat()
        guard lstat(path, &status) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        fileID = status.st_ino
        size = status.st_size
        modified = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec)
        content = switch status.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFLNK: .link(to: try FileManager.default.destinationOfSymbolicLink(atPath: path))
        default: .file(sha256: Self.sha256(try Data(contentsOf: URL(filePath: path))))
        }
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Everything below a folder, hidden items included, with composed paths relative to it.
    /// Follows no links.
    static func all(below root: String) throws -> [String: DiskItem] {
        var items: [String: DiskItem] = [:]
        var open = [""]
        while let folder = open.popLast() {
            for name in try FileManager.default.contentsOfDirectory(atPath: root + "/" + folder) {
                let path = folder + name, item = try DiskItem(at: root + "/" + path)
                items[path.precomposedStringWithCanonicalMapping] = item
                if item.content == .directory { open.append(path + "/") }
            }
        }
        return items
    }
}

/// Compares the disk and the database with the list of originals.
///
/// Uses nothing of the code under test: it walks the folders itself, computes the checksums
/// itself and reads the tables directly.
struct Verifier {
    enum Moment {
        /// A move can be half done, but every file has to be at one of its two places.
        case afterKill
        case afterRecovery
        /// All documents are back in the inbox.
        case afterUndoingAll
    }

    struct Findings: Equatable {
        var lost = 0, duplicated = 0, unresolved = 0
        var problems: [String] = []
        var isClean: Bool { self == Findings() }
    }

    private let folder: TestFolder
    private let originals: [Original]
    private var closedEntries: [String: Entry] = [:]
    private var knownEntries: Set<String> = []
    private var expectations: [(entry: Entry, result: Expectation)] = []

    init(folder: TestFolder) throws {
        self.folder = folder
        originals = try JSONDecoder().decode([Original].self, from: Data(contentsOf: folder.list))
    }

    /// True if the last kill left something for recovery to do.
    var hasUnfinishedEntries: Bool { !expectations.isEmpty }
    var expectsRepeatedMove: Bool { expectations.contains { $0.result == .repeated } }

    mutating func verify(_ moment: Moment) throws -> Findings {
        let disk = try DiskItem.all(below: folder.root.path(percentEncoded: false)), index = try Index(folder.database)
        var findings = Findings()
        count(on: disk, &findings)

        let planned = index.entries.filter { $0.state == "planned" }
        if moment == .afterKill {
            // The database cannot know yet if the moves of the open entries happened.
            let possible = [index] + planned.map(index.after)
            let problems = possible.map { placementProblems(on: disk, $0) }
            if !problems.contains([]) { findings.problems += problems[0] }
            // If recovery itself was killed, what it had to do still holds.
            let known = Set(expectations.map { $0.entry.id })
            expectations += planned.filter { !known.contains($0.id) }.map { ($0, expectation(for: $0, on: disk, index)) }
        } else {
            findings.unresolved = planned.count
            findings.problems += placementProblems(on: disk, index)
            findings.problems += expectations.compactMap { unmet($0.result, for: $0.entry, index) }
            expectations = []
        }
        if moment == .afterUndoingAll {
            findings.problems += index.documents.filter { $0.location.kind != "inbox" }.map { "not in the inbox: \($0.location)" }
        }
        findings.problems += index.damage + historyProblems(index) + changesInClosedEntries(index)
        return findings
    }

    // MARK: Checksums

    private func count(on disk: [String: DiskItem], _ findings: inout Findings) {
        var paths: [DiskItem.Content: [String]] = [:]
        for (path, item) in disk where item.content != .directory && !folder.ownFiles.contains(path) {
            paths[item.content, default: []].append(path)
        }
        for original in originals where original.content != .directory {
            let found = paths.removeValue(forKey: original.content) ?? []
            if found.isEmpty {
                findings.lost += 1
                findings.problems.append("lost: \(original.place)")
            } else if found.count > 1 {
                findings.duplicated += found.count - 1
                findings.problems.append("duplicated: \(found.sorted())")
            }
        }
        findings.problems += paths.values.joined().sorted().map { "additional file: \($0)" }
    }

    // MARK: Places

    /// Every item at the place where it belongs, and nothing else.
    private func placementProblems(on disk: [String: DiskItem], _ index: Index) -> [String] {
        var problems: [String] = []
        var expected = folder.ownFiles.union(folder.ownFolders)
        let documents = Dictionary(uniqueKeysWithValues: index.documents.map { ($0.id, $0) })
        var documentCount = 0
        for original in originals {
            var path: String?
            switch original.place {
            case .fixed(let fixed): path = fixed
            case .folder(let id, let inFolder): path = index.folders[id].map { "\(folder.libraryName)/\($0)/\(inFolder)" }
            case .document(let id, _):
                documentCount += 1
                guard let document = documents[id] else {
                    problems.append("document \(id) is not in the index")
                    continue
                }
                path = self.path(of: document.location, index)
                if .file(sha256: document.sha256 ?? "") != original.content || document.fileID != original.fileID
                    || document.size != path.flatMap({ disk[$0]?.size }) {
                    problems.append("the index describes another file: \(document.location)")
                }
                let allowed = document.location.kind == "inbox" ? ["pending", "review"] : ["filed", "review"]
                if !allowed.contains(document.state) { problems.append("\(document.state) at \(document.location)") }
            }
            guard let path, let item = disk[path], item.content == original.content else {
                problems.append("not at \(path ?? "any place"): \(original.place)")
                continue
            }
            if item.fileID != original.fileID { problems.append("replaced by a copy: \(path)") }
            // The date of a folder changes with every file in it.
            if item.content != .directory, item.modified != original.modified { problems.append("written again: \(path)") }
            expected.insert(path)
        }
        if documents.count != documentCount { problems.append("\(documents.count) documents in the index") }

        for path in index.folders.values {
            let inRoot = "\(folder.libraryName)/\(path)"
            if disk[inRoot]?.content != .directory { problems.append("folder missing: \(path)") }
            expected.insert(inRoot)
            // Created when they are needed.
            expected.formUnion(TestFolder.years.map { "\(inRoot)/\($0)" })
        }
        problems += disk.keys.filter { !expected.contains($0) }.sorted().map { "nobody knows \($0)" }
        return problems
    }

    /// Relative to the test folder.
    private func path(of location: Index.Location, _ index: Index) -> String? {
        switch location.kind {
        case "inbox": "\(folder.inboxName)/\(location.path)"
        case "folder": index.folders[location.folder ?? ""].map { "\(folder.libraryName)/\($0)/\(location.path)" }
        default: "\(folder.libraryName)/\(location.path)"
        }
    }

    // MARK: Journal

    /// The entries of a document lead from the inbox to its place without a gap, and undoing
    /// them one by one leads back. The same holds for the name of a folder.
    private func historyProblems(_ index: Index) -> [String] {
        var problems: [String] = []
        let done = Dictionary(grouping: index.entries.filter { $0.state == "done" }, by: \.item)
        for original in originals {
            guard case .document(let id, let inboxName) = original.place,
                  let document = index.documents.first(where: { $0.id == id })
            else { continue }
            var place = Index.Location(kind: "inbox", folder: nil, path: inboxName), undoable: [String] = []
            for entry in done[id] ?? [] {
                if entry.source != place { problems.append("gap in the journal before entry \(entry.sequence)") }
                if let undone = entry.undoes {
                    if undoable.popLast() != undone { problems.append("wrong order of undos at entry \(entry.sequence)") }
                } else {
                    undoable.append(entry.id)
                }
                place = entry.target
            }
            if document.location != place { problems.append("the journal does not lead to \(document.location)") }
            if undoable.isEmpty != (place.kind == "inbox") { problems.append("cannot be undone to the inbox: \(place)") }
        }
        for (id, path) in index.folders {
            guard let last = done[id]?.last else { continue }
            if last.target.name != path.split(separator: "/").last.map(String.init) {
                problems.append("the journal does not lead to the folder \(path)")
            }
        }
        return problems
    }

    /// A closed entry is history, and no kill may take it back.
    private mutating func changesInClosedEntries(_ index: Index) -> [String] {
        let now = Dictionary(uniqueKeysWithValues: index.entries.map { ($0.id, $0) })
        let changed = closedEntries.values.filter { now[$0.id] != $0 }.map { "closed entry \($0.sequence) has changed" }
        let missing = knownEntries.subtracting(now.keys).map { "entry \($0) has disappeared" }
        closedEntries = now.filter { $0.value.state != "planned" }
        knownEntries = Set(now.keys)
        return changed + missing
    }

    // MARK: Table of section 6.6

    private enum Expectation: String {
        case done = "done", repeated = "repeated", processedAgain = "processed again", leftInPlace = "left in place"
        case inReview = "in review", superseded = "replaced by the newer entry"
    }

    /// What recovery has to do, as far as the disk tells.
    private func expectation(for entry: Entry, on disk: [String: DiskItem], _ index: Index) -> Expectation {
        // Recovery itself was killed while it repeated this move.
        if index.entries.contains(where: { $0.item == entry.item && $0.sequence > entry.sequence }) { return .superseded }
        let target = path(of: entry.target, index) ?? ""
        if disk[target]?.fileID == entry.fileID { return .done }
        // The disk does not distinguish upper and lower case.
        let isTaken = disk.contains { $0.key.lowercased() == target.lowercased() && $0.value.fileID != entry.fileID }
        if isTaken { return .inReview }
        return switch (entry.kind, entry.cause) {
        case ("filing", "user"), ("folderRename", _): .repeated
        case ("filing", _): .processedAgain
        default: .leftInPlace
        }
    }

    private func unmet(_ expectation: Expectation, for entry: Entry, _ index: Index) -> String? {
        let state = index.entries.first { $0.id == entry.id }?.state
        let document = index.documents.first { $0.id == entry.item }
        let isMet = switch expectation {
        case .done: state == "done"
        case .repeated:
            state == "notMoved" && index.entries.contains {
                $0.item == entry.item && $0.sequence > entry.sequence && $0.state == "done"
            }
        case .processedAgain: state == "notMoved" && document?.state == "pending"
        case .inReview: state == "notMoved" && (document == nil || document?.state == "review")
        case .leftInPlace, .superseded: state == "notMoved"
        }
        if isMet { return nil }
        return "entry \(entry.sequence) (\(entry.kind), \(entry.cause)) should be \(expectation.rawValue), "
            + "but is \(state ?? "gone")"
    }
}

typealias Entry = Index.Entry

/// The database, read without the store of the app and without the right to change it.
struct Index {
    struct Location: Equatable, CustomStringConvertible {
        let kind: String
        let folder: String?
        let path: String
        var name: String? { path.split(separator: "/").last.map(String.init) }
        var description: String { "\(kind) \(path)" }
    }
    struct Document {
        let id: String
        var state: String
        var location: Location
        let fileID: UInt64
        let size: Int64
        let sha256: String?
    }
    struct Entry: Equatable {
        let id: String
        let sequence: Int64
        let kind, cause, state: String
        /// The document or the folder.
        let item: String
        let source, target: Location
        let fileID: UInt64
        let undoes: String?
    }

    /// Paths by ID.
    private(set) var folders: [String: String]
    private(set) var documents: [Document]
    /// Oldest first.
    let entries: [Entry]
    let damage: [String]

    init(_ database: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: database.path(percentEncoded: false), configuration: configuration)
        func location(_ row: Row, _ prefix: String) -> Location {
            Location(kind: row["\(prefix)_kind"], folder: row["\(prefix)_folder_id"], path: row["\(prefix)_path"])
        }
        (folders, documents, entries, damage) = try queue.read { db in
            let folders = try Row.fetchAll(db, sql: "SELECT id, path FROM folder")
                .map { ($0["id"] as String, $0["path"] as String) }
            let documents = try Row.fetchAll(db, sql: "SELECT * FROM document").map { row in
                Document(
                    id: row["id"], state: row["state"], location: location(row, "location"),
                    fileID: UInt64(bitPattern: row["file_id"]), size: row["size"], sha256: row["sha256"])
            }
            let entries = try Row.fetchAll(db, sql: "SELECT * FROM journal ORDER BY sequence").map { row in
                Entry(
                    id: row["id"], sequence: row["sequence"], kind: row["kind"], cause: row["cause"], state: row["state"],
                    item: row["document_id"] ?? row["folder_id"], source: location(row, "source"),
                    target: location(row, "target"), fileID: UInt64(bitPattern: row["file_id"]), undoes: row["undoes"])
            }
            let check = try String.fetchAll(db, sql: "PRAGMA integrity_check")
            return (Dictionary(uniqueKeysWithValues: folders), documents, entries, check == ["ok"] ? [] : check)
        }
    }

    /// As it would be if the move of this entry had happened.
    func after(_ entry: Entry) -> Index {
        var index = self
        if let position = documents.firstIndex(where: { $0.id == entry.item }) {
            index.documents[position].location = entry.target
            index.documents[position].state = entry.target.kind == "inbox" ? "review" : "filed"
        } else {
            let old = entry.source.path
            index.folders = folders.mapValues { path in
                path == old || path.hasPrefix(old + "/") ? entry.target.path + path.dropFirst(old.count) : path
            }
        }
        return index
    }
}
