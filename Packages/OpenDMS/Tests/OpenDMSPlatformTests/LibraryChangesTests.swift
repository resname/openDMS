import CryptoKit
import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// "Reads" the checksum, so that a text belongs to exactly one content.
private struct ChecksumReader: TextRecognizer {
    func recognize(_ file: URL) async throws -> [PageText] {
        [PageText(page: 1, text: try await CoordinatedFileStore().sha256(of: file), source: .ocr)]
    }
}

/// Plays the user in Finder and in the app, and remembers which file really belongs to which document.
private final class Play {
    let library = try! TestLibrary()
    let services: Services
    let folders: FolderService
    let librarian: Librarian
    var random: SeededNumbers
    var log: [String] = []
    /// The file of every document. It can be anywhere, also outside the library.
    var truth: [DocumentID: UInt64] = [:]
    /// In the order in which they were filed, so that a seed always plays the same.
    private var ids: [DocumentID] = []
    private let manager = FileManager.default
    private var outside: URL { library.root.appending(path: "Outside") }
    private let names = ["x.pdf", "y.pdf", "z.pdf", "X.pdf", "Beho\u{308}rde.pdf", "q.jpg"]

    init(seed: Int) async throws {
        random = SeededNumbers(state: UInt64(seed) &* 7919 &+ 13)
        for _ in 0..<8 { _ = random.next() }
        services = library.services()
        folders = FolderService(files: library.files, store: library.store, roots: library.roots, filer: services.filer)
        librarian = Librarian(
            files: library.files, store: library.store, roots: library.roots, filer: services.filer, recognizer: ChecksumReader(),
            clock: library.tick)
        for path in ["A/N", "Free", "Free/Sub", ".Trash", "_Inbox/Deep"] { try library.addFolder(path) }
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        for path in ["A", "B", "A/N"] {
            let id = try library.store.folders().first { $0.path == path }?.id ?? FolderID()
            try library.store.save(Folder(
                id: id, path: path, fileID: try library.files.entry(at: url(path))?.fileID, details: "", subfolderPerYear: false,
                isActive: true))
        }
        for _ in 0..<6 { try await fileNewDocument() }
    }

    // MARK: Looking

    func url(_ path: String) -> URL { library.url.appending(path: path) }
    func sha256(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }
    /// All items below the library by their composed path.
    func items() throws -> [String: FileEntry] {
        let paths = manager.enumerator(atPath: library.url.path(percentEncoded: false))?.compactMap { $0 as? String } ?? []
        return Dictionary(uniqueKeysWithValues: try paths.compactMap { path in
            // Also what the app cannot see now.
            try CoordinatedFileStore().entry(at: url(path)).map { (path.precomposedStringWithCanonicalMapping, $0) }
        })
    }
    /// Nobody looks for a document there.
    func isHidden(_ path: String) -> Bool { path.hasPrefix(".") || path.hasPrefix("_Inbox/Deep/") }
    func isInInbox(_ path: String) -> Bool { path.hasPrefix("_Inbox") }
    func document(_ id: DocumentID) throws -> Document { try #require(try library.store.document(id)) }
    func place(of document: Document) throws -> String? {
        library.roots.url(for: document.location, folders: try library.store.folders()).map {
            String($0.path(percentEncoded: false).dropFirst(library.url.path(percentEncoded: false).count)).precomposedStringWithCanonicalMapping
        }
    }
    /// The folder is where the index says, with its own ID.
    func isSettled(_ document: Document) throws -> Bool {
        guard case .folder(let id, _) = document.location else { return true }
        let folder = try #require(try library.store.folders().first { $0.id == id })
        return try !folder.path.isEmpty && items()[folder.path]?.fileID == folder.fileID
    }
    private func owner(of item: FileEntry) -> DocumentID? { truth.first { $0.value == item.fileID }?.key }

    /// Nobody could find the file of this document again if it gets another place: it has neither the
    /// ID nor the content that the index knows.
    private func isFixed(_ item: FileEntry) throws -> Bool {
        guard let id = owner(of: item) else { return false }
        let document = try document(id)
        return document.fileID != item.fileID && document.sha256 != sha256(item.url)
    }

    /// By design, the app takes a new file in the place of a document for the document, if its own file
    /// is nowhere. So nothing that belongs to nobody gets there.
    private func isPlaceOfAGoneDocument(_ path: String, _ items: [String: FileEntry]) throws -> Bool {
        let here = Set(items.filter { !isHidden($0.key) }.values.map(\.fileID))
        return try truth.contains { id, fileID in
            try !here.contains(fileID) && place(of: document(id))?.lowercased() == path.lowercased()
        }
    }

    // MARK: In Finder

    private func pick<Value>(_ values: some Collection<Value>) -> Value? { values.randomElement(using: &random) }
    func chance(_ part: Int, of whole: Int) -> Bool { Int.random(in: 0..<whole, using: &random) < part }

    func act() async throws {
        let items = try items()
        let files = items.filter { !$0.value.isDirectory && !isInInbox($0.key) }.sorted { $0.key < $1.key }
        let directories = items.filter { $0.value.isDirectory }.map(\.key).sorted()
        guard let (path, item) = pick(files), let name = pick(names), let directory = pick(directories + [""]) else { return }
        let target = directory.isEmpty ? name : "\(directory)/\(name)", isFree = try library.files.entry(at: url(target)) == nil
        let isStranger = owner(of: item) == nil
        switch Int.random(in: 0..<24, using: &random) {
        case 0..<7:
            guard isFree, try !isFixed(item), try !isStranger || !isPlaceOfAGoneDocument(target, items) else { return }
            try library.moveByHand(path, to: target)
            log.append("move \(path) to \(target)")
        case 7, 8:
            guard let (other, otherItem) = pick(files), other != path, try !isFixed(item), try !isFixed(otherItem),
                  !isStranger, owner(of: otherItem) != nil
            else { return }
            for (old, new) in [(path, "T"), (other, path), ("T", other)] { try library.moveByHand(old, to: new) }
            log.append("swap \(path) and \(other)")
        case 9, 10:
            guard try !isStranger && !isFixed(item) else { return }
            // A copy can have the place by now.
            let listed = try owner(of: item).flatMap { try place(of: document($0)) }
            if let there = listed.flatMap({ items[$0] }), owner(of: there) == nil { return }
            try manager.moveItem(at: url(path), to: outside.appending(path: "\(item.fileID)"))
            log.append("take out \(path)")
        case 11, 12:
            guard isFree, let name = pick(try manager.contentsOfDirectory(atPath: outside.path(percentEncoded: false)).sorted()) else { return }
            try manager.moveItem(at: outside.appending(path: name), to: url(target))
            log.append("bring back \(name) to \(target)")
        case 13:
            guard isFree, try !isPlaceOfAGoneDocument(target, items) else { return }
            try Data(contentsOf: url(path)).write(to: url(target), options: .withoutOverwriting)
            log.append("copy \(path) to \(target)")
        case 14:
            guard isFree, try !isPlaceOfAGoneDocument(target, items) else { return }
            try library.addFile(target)
            log.append("add \(target)")
        case 15:
            // With a new ID and somewhere else, nobody could recognize it after that.
            if let id = owner(of: item), try document(id).fileID != item.fileID, try place(of: document(id)) != path { return }
            try library.edit(path, atomically: false)
            log.append("edit \(path)")
        case 16, 17:
            // An app that saves into a new file. Nobody could recognize it somewhere else than the index says.
            guard let id = owner(of: item), case let document = try document(id), document.state != .missing,
                  try place(of: document) == path, try isSettled(document)
            else { return }
            try library.edit(path, atomically: true)
            truth[id] = try library.files.entry(at: url(path))?.fileID
            log.append("save \(path)")
        case 18:
            // iCloud gives the file another ID.
            let isKnown = try owner(of: item).map { try document($0).sha256 == sha256(item.url) } ?? true
            guard isKnown else { return }
            try Data(contentsOf: url(path)).write(to: url(path), options: .atomic)
            if let id = owner(of: item) { truth[id] = try library.files.entry(at: url(path))?.fileID }
            log.append("renew \(path)")
        case 19:
            guard let folder = pick(directories.filter { !isHidden($0) && !isInInbox($0) }),
                  let name = pick(["A", "B", "N", "C", "Free"])
            else { return }
            let inside = files.filter { $0.key.hasPrefix(folder + "/") }.map(\.value)
            guard try !inside.contains(where: isFixed), directory != folder, !directory.hasPrefix(folder + "/"),
                  !isInInbox(directory)
            else { return }
            // A stranger in the folder could get into the place of a document that is gone.
            guard !inside.contains(where: { owner(of: $0) == nil }) else { return }
            let target = directory.isEmpty ? name : "\(directory)/\(name)"
            if (try? library.moveByHand(folder, to: target)) != nil { log.append("move folder \(folder) to \(target)") }
        default:
            try await actInTheApp(name)
        }
    }

    // MARK: In the app

    private func actInTheApp(_ name: String) async throws {
        guard let id = pick(ids) else { return }
        let folders = try library.store.folders().filter(\.isActive), folder = pick(folders)
        switch Int.random(in: 0..<6, using: &random) {
        case 0, 1: try await fileNewDocument()
        case 2, 3:
            guard let folder, try !document(id).location.isInInbox else { return }
            let moved = try? await services.filer
                .move(id, to: folder.id, subfolder: chance(1, of: 3) ? "2025" : nil, name: name, kind: .correction, trigger: .user)
            try await afterMove(id, moved, "correct")
        case 4:
            guard let entry = try services.undo.undoableEntry(for: id) else { return }
            let moved = try? await services.undo.undo(entry.id)
            try await afterMove(id, moved, "undo")
        default:
            guard let folder, let name = pick(["A", "B", "N", "C"]) else { return }
            if let renamed = try? await services.filer.renameFolder(folder.id, to: name) {
                log.append("rename \(folder.path) to \(renamed.path)")
            }
        }
    }

    private func afterMove(_ id: DocumentID, _ moved: Document?, _ what: String) async throws {
        guard let moved, let place = try place(of: moved), let item = try items()[place] else { return }
        log.append("\(what) to \(place)")
        if item.fileID != truth[id] {
            // The app may take a file with the same content if the original is gone.
            let isHere = try items().contains { $0.value.fileID == truth[id] && !isHidden($0.key) }
            #expect(!isHere && owner(of: item) == nil, "\(what) took another file: \(log)")
            truth[id] = item.fileID
        }
    }

    private func fileNewDocument() async throws {
        let count = ids.count + 1
        let folder = try #require(pick(try library.store.folders().filter { $0.isActive && !$0.path.isEmpty }))
        let inbox = "New \(count).pdf", id = try await library.addDocument(at: .inbox(name: inbox))
        ids.append(id)
        truth[id] = try document(id).fileID
        try library.store.saveText([PageText(page: 1, text: try document(id).sha256 ?? "", source: .ocr)], for: id)
        _ = try? await services.filer.move(
            id, to: folder.id, subfolder: nil, name: names[count % 3], kind: .filing, trigger: .user)
        log.append("file \(inbox) in \(folder.path)")
    }

    // MARK: Checking

    /// - Parameter isEverythingVisible: No folder is closed, and no content is only in iCloud.
    func compare(isEverythingVisible: Bool) async throws {
        let before = try ids.map(document), paths = library.paths(), checksums = library.checksums()
        let report = try await librarian.compare()
        log.append("compare")
        #expect(library.paths() == paths && library.checksums() == checksums)
        let items = try items(), closed = library.files.state.withLock { $0.unreadable }
        let isIncomplete = items.contains { path, item in
            item.isDirectory && !isHidden(path) && closed.contains(item.url.lastPathComponent)
        }
        if isIncomplete { #expect(report.missing.isEmpty, "\(log)") }
        for old in before where !old.location.isInInbox {
            let id = old.id, new = try document(id), isSettled = try isSettled(new)
            let real = items.first { $0.value.fileID == truth[id] }?.key, place = try place(of: new)
            // The app would show words that are not in the file anymore.
            let text = try library.store.text(of: id).first?.text
            #expect(text == nil || text == new.sha256, "old text: \(log)")
            let description = "\(new.state) at \(place ?? "-"), really at \(real ?? "-"): \(log)"
            if report.unchecked.contains(id) || report.inInbox.contains(id) {
                #expect(new == old, "\(description)")
                // Only an edited file or an open question about its folder can leave it unclear. Then the
                // index has the old place, whatever is there now.
                let isPlain = isSettled && real.map { sha256(url($0)) == new.sha256 && items[$0]?.fileID == new.fileID } == true
                #expect(!isPlain || !isEverythingVisible || report.inInbox.contains(id), "not followed: \(description)")
                continue
            }
            if new.state != .missing, isSettled, let place, let item = items[place] {
                #expect(owner(of: item) == id || owner(of: item) == nil, "another document: \(description)")
            }
            if let real, !isHidden(real), !isInInbox(real) {
                // In the place of another document whose own file is gone, and with another content than both.
                let isInPlaceOfAnother = try before.contains { try $0.id != id && $0.state != .missing && self.place(of: $0) == real }
                let isEdited = sha256(url(real)) != old.sha256
                if old.state == .missing, new == old, isInPlaceOfAnother, isEdited { continue }
                #expect(new.state != .missing || (old.state == .missing && !isEverythingVisible), "not missing: \(description)")
                // A new file in its place could not be read, and elsewhere was a copy of the old content.
                if !isEverythingVisible, let place, place != real, let item = items[place], owner(of: item) == nil,
                   new.sha256 == old.sha256, sha256(item.url) == old.sha256 {
                    truth[id] = item.fileID
                }
                guard isSettled, isEverythingVisible else { continue }
                // Of two files with the same content and new IDs, nobody can tell which one it was.
                if let place, place != real, let item = items[place], sha256(item.url) == sha256(url(real)) {
                    truth[id] = item.fileID
                    continue
                }
                #expect(place == real, "\(description)")
            } else if real.map({ isInInbox($0) && !isHidden($0) }) != true, isSettled, isEverythingVisible, new.state != .missing {
                let item = place.flatMap { items[$0] }
                #expect(item.map { sha256($0.url) } == new.sha256, "gone: \(description)")
                truth[id] = item?.fileID
            }
        }
        if isEverythingVisible {
            // As the engine does.
            var last: DocumentID?
            repeat { last = try await librarian.readTexts(after: last, atMost: 2).last } while last != nil
            for document in try ids.map(document) where document.state != .missing && !document.location.isInInbox {
                let item = try place(of: document).flatMap { items[$0] }
                guard item?.fileID == document.fileID, !document.reasons.contains(.fileReplaced) else { continue }
                let text = try library.store.text(of: document.id).first?.text
                // By design, an edit in place that keeps the size goes unnoticed.
                #expect(text != nil && text == document.sha256, "not read: \(log)")
            }
        }
        let after = try ids.map(document), again = try await librarian.compare()
        if isEverythingVisible {
            #expect(again.moved.isEmpty && again.missing.isEmpty && again.returned.isEmpty, "changed again: \(log)")
            let changed = try after.filter { try document($0.id) != $0 }.map { ($0, try document($0.id)) }
            #expect(changed.isEmpty, "changed again: \(changed) \(log)")
        }
    }

    /// The user answers what the settings ask.
    func settleFolders() async throws {
        for _ in 1...3 {
            let check = try await folders.refresh(), items = try items()
            for id in check.unchecked + check.missing {
                let folder = try #require(try library.store.folders().first { $0.id == id })
                let own = items.first { path, item in
                    item.isDirectory && item.fileID == folder.fileID && !isInInbox(path) && !isHidden(path)
                }?.key
                if let own { _ = try? await folders.relocate(id, to: url(own)) } else { try await folders.deactivate(id) }
            }
        }
    }
}

/// Whatever happens in Finder and in the app, the index has the real place of every document afterwards,
/// and no document has the file of another one.
@Test(arguments: 0..<24) func followsRandomChangesInFinder(seed: Int) async throws {
    let play = try await Play(seed: seed)
    for round in 0..<5 {
        for _ in 0..<Int.random(in: 1...9, using: &play.random) { try await play.act() }
        if play.chance(1, of: 2) {
            try await play.settleFolders()
        } else {
            _ = try await play.folders.refresh()
        }
        play.log.append("refresh")
        switch round {
        case 1:
            play.library.files.state.withLock { _ = $0.unreadable.insert("Sub") }
            try await play.compare(isEverythingVisible: false)
            play.library.files.state.withLock { $0.unreadable = [] }
        case 2:
            for (path, item) in try play.items().sorted(by: { $0.key < $1.key }) where !item.isDirectory && !play.isHidden(path) {
                if play.chance(1, of: 2) { try play.library.files.makePlaceholder(item.url) }
            }
            try await play.compare(isEverythingVisible: false)
            play.library.files.state.withLock { $0.placeholders = [] }
        default: break
        }
        try await play.compare(isEverythingVisible: true)
    }
    try await play.settleFolders()
    try await play.compare(isEverythingVisible: true)
}
