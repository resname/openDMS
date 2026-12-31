import CryptoKit
import Foundation
import GRDB

/// An item that existed before the first operation. The list of all of them is written to
/// the disk before anything moves.
struct Original: Codable {
    enum Place: Codable {
        /// Moves with its document.
        case document(id: String, inboxName: String)
        /// A folder in the settings. Only its name and the folder around it can change.
        case configured(id: String, hasYears: Bool)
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
        /// With what recovery reported, as `outcome:ID`.
        case afterRecovery(outcomes: [String])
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
    private var unfinished: [Unfinished] = []

    init(folder: TestFolder) throws {
        self.folder = folder
        originals = try JSONDecoder().decode([Original].self, from: Data(contentsOf: folder.list))
    }

    /// True if the last kill left something for recovery to do.
    var hasOpenEntries: Bool { unfinished.contains { $0.outcome != nil } }
    var expectsRepeatedMove: Bool { unfinished.contains { $0.outcome != nil && $0.result == .repeated } }

    mutating func verify(_ moment: Moment) throws -> Findings {
        let disk = try DiskItem.all(below: folder.root.path(percentEncoded: false)), index = try Index(folder.database)
        var findings = Findings()
        count(on: disk, &findings)

        let planned = index.entries.filter { $0.state == "planned" }
        if case .afterKill = moment {
            // The database cannot know yet if the moves of the open entries happened.
            let possible = [index] + planned.map(index.after)
            let problems = possible.map { placementProblems(on: disk, $0) }
            if !problems.contains([]) { findings.problems += problems[0] }
            let known = Dictionary(uniqueKeysWithValues: unfinished.map { ($0.entry.id, $0.result) })
            // If recovery itself was killed, what it had to do still holds, but the next run
            // reports only what is still open.
            unfinished = unfinished.map { Unfinished(entry: $0.entry, result: $0.result, outcome: nil) }
                .filter { old in !planned.contains { $0.id == old.entry.id } }
            unfinished += planned.map { entry in
                let now = expectation(for: entry, on: disk, index)
                return Unfinished(entry: entry, result: known[entry.id] ?? now, outcome: outcome(of: now, for: entry, index))
            }
        } else {
            findings.unresolved = planned.count
            findings.problems += placementProblems(on: disk, index)
            findings.problems += unfinished.compactMap { unmet($0.result, for: $0.entry, index) }
            if case .afterRecovery(let outcomes) = moment { findings.problems += differences(in: outcomes) }
            unfinished = []
        }
        if case .afterUndoingAll = moment {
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
        var documentCount = 0, folderCount = 0
        for original in originals {
            var path: String?
            switch original.place {
            case .fixed(let fixed): path = fixed
            case .configured(let id, let hasYears):
                folderCount += 1
                path = index.folders[id].map { "\(folder.libraryName)/\($0)" }
                // Created when they are needed.
                if hasYears, let path { expected.formUnion(TestFolder.years.map { "\(path)/\($0)" }) }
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
        if index.folders.count != folderCount { problems.append("\(index.folders.count) folders in the index") }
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
    ///
    /// Entries that were interrupted count as well: they have to start at the right place, and
    /// an undo has to name the newest move and lead back to where that one started.
    private func historyProblems(_ index: Index) -> [String] {
        var problems: [String] = []
        let entries = Dictionary(grouping: index.entries, by: \.item)
        for original in originals {
            guard case .document(let id, let inboxName) = original.place,
                  let document = index.documents.first(where: { $0.id == id })
            else { continue }
            var place = Index.Location(kind: "inbox", folder: nil, path: inboxName), undoable: [Entry] = []
            for entry in entries[id] ?? [] {
                if entry.source != place { problems.append("gap in the journal before entry \(entry.sequence)") }
                // The folder is known by its ID, so its present name does not matter.
                problems += undoProblems(entry, undoable.last) { entry.target.isPlace($0.source) }
                guard entry.state == "done" else { continue }
                if entry.undoes == nil { undoable.append(entry) } else { _ = undoable.popLast() }
                place = entry.target
            }
            if document.location != place { problems.append("the journal does not lead to \(document.location)") }
            if undoable.isEmpty != (place.kind == "inbox") { problems.append("cannot be undone to the inbox: \(place)") }
        }
        for (id, path) in index.folders {
            var name: String?, undoable: [Entry] = []
            for entry in entries[id] ?? [] {
                if let name, entry.source.name != name { problems.append("gap in the journal before entry \(entry.sequence)") }
                // The folder around it can have another name by now. It gets back only its own.
                problems += undoProblems(entry, undoable.last) { entry.target.name == $0.source.name }
                if entry.source.parent != entry.target.parent {
                    problems.append("entry \(entry.sequence) moves a folder to another one")
                }
                guard entry.state == "done" else { continue }
                if entry.undoes == nil { undoable.append(entry) } else { _ = undoable.popLast() }
                name = entry.target.name
            }
            if let name, name != Index.Location(kind: "library", folder: nil, path: path).name {
                problems.append("the journal does not lead to the folder \(path)")
            }
        }
        return problems
    }

    /// - Parameter leadsBack: If the target fits to the move that is undone.
    private func undoProblems(_ entry: Entry, _ newest: Entry?, leadsBack: (Entry) -> Bool) -> [String] {
        if (entry.kind == "undo") != (entry.undoes != nil) { return ["entry \(entry.sequence) is half an undo"] }
        guard let undone = entry.undoes else { return [] }
        guard let newest, newest.id == undone else { return ["wrong order of undos at entry \(entry.sequence)"] }
        return leadsBack(newest) ? [] : ["undo \(entry.sequence) leads to \(entry.target) instead of \(newest.source)"]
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

    /// What the next run of recovery has to report. The names are those of `RecoveryOutcome`.
    private func outcome(of expectation: Expectation, for entry: Entry, _ index: Index) -> String {
        switch expectation {
        case .done: return "completed:\(entry.id)"
        case .repeated: return "repeated:\(entry.id)"
        case .processedAgain: return "reprocess:\(entry.item)"
        case .inReview: return "bothFound:\(entry.id)"
        case .leftInPlace: return "leftInPlace:\(entry.id)"
        case .superseded:
            let newest = index.entries.last { $0.item == entry.item }
            return (["planned", "done"].contains(newest?.state) ? "repeated:" : "leftInPlace:") + entry.id
        }
    }

    /// Every open entry needs exactly the right outcome, and there is none for anything else.
    private func differences(in reported: [String]) -> [String] {
        var additional = reported
        let missing = unfinished.compactMap(\.outcome).filter { outcome in
            guard let position = additional.firstIndex(of: outcome) else { return true }
            additional.remove(at: position)
            return false
        }
        return missing.map { "recovery did not report \($0)" } + additional.map { "recovery reported \($0) without a reason" }
    }

    private func unmet(_ expectation: Expectation, for entry: Entry, _ index: Index) -> String? {
        let now = index.entries.first { $0.id == entry.id }, state = now?.state
        let document = index.documents.first { $0.id == entry.item }
        // Nothing else has run since, so all of these come from recovery.
        let newer = index.entries.filter { $0.item == entry.item && $0.sequence > entry.sequence }
        if now?.isMove(like: entry) != true { return "entry \(entry.sequence) was changed by recovery" }
        if let other = newer.first(where: { !$0.repeats(entry) }) {
            return "entry \(other.sequence) to \(other.target) does not repeat entry \(entry.sequence) to \(entry.target)"
        }
        let isMet = switch expectation {
        case .done: state == "done" && newer.isEmpty
        case .repeated: state == "notMoved" && newer.last?.state == "done"
        case .processedAgain: state == "notMoved" && newer.isEmpty && document?.state == "pending"
        case .inReview: state == "notMoved" && newer.isEmpty && (document == nil || document?.state == "review")
        case .leftInPlace: state == "notMoved" && newer.isEmpty
        case .superseded: state == "notMoved"
        }
        if isMet { return nil }
        return "entry \(entry.sequence) (\(entry.kind), \(entry.cause)) should be \(expectation.rawValue), "
            + "but is \(state ?? "gone")"
    }

    private struct Unfinished {
        /// As the kill left it.
        let entry: Entry
        let result: Expectation
        /// `nil` if it is closed already.
        let outcome: String?
    }
}

/// A taken name gets ` (2)`, ` (3)` and so on before its extension.
enum Suffix {
    /// True for the wanted path itself, and for the same one with one number more.
    static func isSame(_ path: String, orNumbered wanted: String) -> Bool {
        path == wanted || path.replacing(/\ \(([2-9]|[1-9][0-9]+)\)(?=\.[A-Za-z]+$)/, with: "") == wanted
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
        var parent: [Substring] { path.split(separator: "/").dropLast() }
        var description: String { "\(kind) \(path)" }

        func isPlace(_ wanted: Location) -> Bool {
            kind == wanted.kind && folder == wanted.folder && Suffix.isSame(path, orNumbered: wanted.path)
        }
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

        /// The same entry, whatever became of it.
        func isMove(like other: Entry) -> Bool {
            (kind, cause, item, fileID) == (other.kind, other.cause, other.item, other.fileID)
                && (source, target, undoes) == (other.source, other.target, other.undoes)
        }

        /// The same move once more. Only a document can get a suffix.
        func repeats(_ other: Entry) -> Bool {
            (kind, cause, item, fileID) == (other.kind, other.cause, other.item, other.fileID) && source == other.source
                && undoes == nil && (kind == "folderRename" ? target == other.target : target.isPlace(other.target))
        }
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
