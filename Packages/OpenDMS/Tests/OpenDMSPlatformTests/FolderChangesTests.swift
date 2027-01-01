import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// The same numbers for the same seed, so a failure can be repeated.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

/// Random changes in Finder and in the app, and then `refresh`. The disk is the truth: no document
/// lands in a wrong folder, and no folder disappears from the list in silence.
///
/// With an odd seed, the Mac is started again before each `refresh`. The large seeds once found mistakes.
@Test(arguments: [1015, 1041, 1308, 1359] + Array(0..<16)) func followsRandomChanges(seed: Int) async throws {
    var random = SeededNumbers(state: UInt64(seed) &* 7919 &+ 13)
    for _ in 0..<8 { _ = random.next() }
    let library = try TestLibrary(), services = library.services(), manager = FileManager.default
    let service = FolderService(files: library.files, store: library.store, roots: library.roots, filer: services.filer)
    func fileID(_ path: String) throws -> UInt64? { try library.files.entry(at: library.url.appending(path: path))?.fileID }
    for path in ["A", "B", "A/N", "A/N/M", "B/K", "D"] {
        if try fileID(path) == nil { try library.addFolder(path) }
        let id = try library.store.folders().first { $0.path == path }?.id ?? FolderID()
        try library.store.save(Folder(
            id: id, path: path, fileID: try fileID(path), details: "", subfolderPerYear: false, isActive: true))
    }
    for path in ["Free", "Free/Sub"] { try library.addFolder(path) }
    let outside = library.root.appending(path: "Outside")
    try manager.createDirectory(at: outside, withIntermediateDirectories: false)

    func directories() -> [String] {
        (manager.enumerator(atPath: library.url.path(percentEncoded: false))?.compactMap { $0 as? String } ?? [])
            .filter { path in
                !path.hasPrefix("_Inbox")
                    && (try? library.files.entry(at: library.url.appending(path: path)))??.isDirectory == true
            }.sorted()
    }
    /// The real places of all directories.
    func places() throws -> [UInt64: String] {
        Dictionary(uniqueKeysWithValues: try directories().compactMap { path in
            try fileID(path).map { ($0, path.precomposedStringWithCanonicalMapping) }
        })
    }

    var log: [String] = [], removed: Set<FolderID> = [], count = 0
    /// Files something into a folder. It either gets there, or nothing moves.
    func file(into folder: Folder, closed: String?) async throws {
        count += 1
        let name = "\(count).pdf", document = try await library.addDocument(at: .inbox(name: name))
        let isElsewhere = try places().keys.contains { $0 == folder.fileID }
        func move() async throws {
            _ = try? await services.filer
                .move(document, to: folder.id, subfolder: nil, name: name, kind: .filing, trigger: .user)
        }
        if let closed { try await library.withoutAccess(to: closed, move) } else { try await move() }
        guard let path = library.paths().first(where: { $0.hasSuffix("/\(name)") }), !path.hasPrefix("_Inbox") else { return }
        #expect(try fileID(String(path.dropLast(name.count + 1))) == folder.fileID || !isElsewhere, "wrong folder: \(log)")
    }

    for round in 0..<4 {
        for _ in 0..<Int.random(in: 1...5, using: &random) {
            let all = directories(), names = ["A", "B", "N", "M", "K", "D", "Free", "a", "X", "Y"]
            guard let path = all.randomElement(using: &random), let name = names.randomElement(using: &random) else { break }
            let parents = [""] + all.filter { $0 != path && !$0.hasPrefix(path + "/") }
            let parent = parents.randomElement(using: &random) ?? "", target = parent.isEmpty ? name : "\(parent)/\(name)"
            switch Int.random(in: 0..<12, using: &random) {
            case 0...4:
                if (try? library.moveByHand(path, to: target)) != nil { log.append("move \(path) to \(target)") }
            case 5, 6:
                if (try? library.addFolder(target)) != nil { log.append("create \(target)") }
            case 7:
                if let other = all.randomElement(using: &random), other != path, !other.hasPrefix(path + "/"), !path.hasPrefix(other + "/") {
                    for (old, new) in [(path, "T"), (other, path), ("T", other)] { try library.moveByHand(old, to: new) }
                    log.append("swap \(path) and \(other)")
                }
            case 8:
                if (try? manager.moveItem(at: library.url.appending(path: path), to: outside.appending(path: name))) != nil {
                    log.append("take out \(path) as \(name)")
                }
            case 9:
                if (try? manager.moveItem(at: outside.appending(path: name), to: library.url.appending(path: target))) != nil {
                    log.append("bring back \(name) as \(target)")
                }
            case 10:
                guard let folder = try library.store.folders().randomElement(using: &random) else { break }
                if Bool.random(using: &random) {
                    try await service.deactivate(folder.id)
                    removed.insert(folder.id)
                    log.append("remove \(folder.path)")
                } else if let renamed = try? await service.renameFolder(folder.id, to: name) {
                    log.append("rename \(folder.path) to \(renamed.path)")
                }
            default:
                guard let folder = try library.store.folders().filter(\.isActive).randomElement(using: &random) else { break }
                try await file(into: folder, closed: Bool.random(using: &random) ? directories().randomElement(using: &random) : nil)
            }
        }

        var store = library.store, current = service
        if seed % 2 == 1 {
            store = try library.restartedStore()
            let services = library.services(store: store)
            current = FolderService(files: library.files, store: store, roots: library.roots, filer: services.filer)
            _ = try await services.recovery.run()
        }
        let before = try store.folders(), paths = library.paths(), checksums = library.checksums(), real = try places()
        let closed = round == 1 ? directories().randomElement(using: &random) : nil
        var check = FolderCheck(missing: [], unchecked: [])
        func refresh() async throws { check = try await current.refresh() }
        if let closed {
            log.append("close \(closed)")
            try await library.withoutAccess(to: closed, refresh)
        } else {
            try await refresh()
        }
        let after = try store.folders()
        log.append("refresh")
        #expect(library.paths() == paths && library.checksums() == checksums)
        for (old, new) in zip(before, after) {
            #expect(old.id == new.id)
            if !old.isActive { #expect(!new.isActive, "came back: \(old.path) \(log)") }
            if !new.isActive, new.lostPath == nil { #expect(removed.contains(new.id), "left in silence: \(old.path) \(log)") }
            guard old.isActive, !check.unchecked.contains(old.id) else { continue }
            if let place = old.fileID.flatMap({ real[$0] }) {
                #expect(new.isActive && new.path == place, "\(old.path) is at \(place): \(log)")
            } else if new.fileID == old.fileID {
                #expect(check.missing.contains(new.id), "missing in silence: \(old.path) \(log)")
            }
        }
        #expect(after.allSatisfy { $0.lostPath == nil || check.missing.contains($0.id) })
        let active = after.filter(\.isActive)
        #expect(Set(active.map { $0.path.lowercased() }).count == active.count, "twice in the list: \(active.map(\.path)) \(log)")
        // Without a closed folder, a second run has nothing left to do.
        if closed == nil {
            #expect(try await current.refresh() == check && store.folders() == after, "changed again: \(log)")
        }
        for folder in active { try await file(into: folder, closed: nil) }

        guard round == 3 else { continue }
        // The user answers what the app asks, and everything is settled after that.
        // One can have the place that the index still has for another one, which comes first then.
        for id in Array(repeating: check.unchecked, count: check.unchecked.count).joined() {
            guard let folder = try store.folders().first(where: { $0.id == id }), let place = folder.fileID.flatMap({ real[$0] }) else { continue }
            _ = try? await current.relocate(id, to: library.url.appending(path: place))
        }
        #expect(try await current.refresh().unchecked == [], "not settled: \(log)")
    }
}
