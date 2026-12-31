import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// A library whose folders have their file IDs in the index, as `FolderService` saves them.
private struct Folders {
    let library: TestLibrary
    let services: Services
    let service: FolderService
    var store: SQLiteStore { library.store }

    init(_ library: TestLibrary? = nil, files: TestFiles? = nil, store: (any Store)? = nil) throws {
        self.library = try library ?? TestLibrary()
        let files = files ?? self.library.files
        services = self.library.services(files: files, store: store)
        service = FolderService(files: files, store: store ?? self.library.store, roots: self.library.roots, filer: services.filer)
        guard library == nil else { return }
        for folder in [self.library.a, self.library.b] { try save(folder) }
    }

    func id(_ path: String) throws -> UInt64 { try #require(try library.files.entry(at: library.url.appending(path: path))).fileID }

    func save(_ folder: Folder) throws {
        var folder = folder
        folder.fileID = try id(folder.path)
        try store.save(folder)
    }

    /// Creates it on the disk as well.
    func addFolder(_ path: String) throws -> Folder {
        try library.addFolder(path)
        try save(Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: true))
        return try #require(try store.folders().last)
    }

    func folder(_ id: FolderID) throws -> Folder { try #require(try store.folders().first { $0.id == id }) }
    func paths() throws -> [String] { try store.folders().map(\.path) }
    func document(in folder: Folder, _ path: String = "x.pdf") async throws -> DocumentID {
        try await library.addDocument(at: .folder(folder.id, path: path), state: .filed)
    }

    /// Filing into this folder is refused, and nothing moves.
    func expectNoFiling(into id: FolderID, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let name = "\(UUID()).pdf", document = try await library.addDocument(at: .inbox(name: name)), paths = library.paths()
        await #expect(throws: FilingError.folderMissing(id), sourceLocation: sourceLocation) {
            try await services.filer.move(document, to: id, subfolder: nil, name: "y.pdf", kind: .filing, trigger: .user)
        }
        #expect(library.paths() == paths, sourceLocation: sourceLocation)
    }

    /// Filing into this folder puts the file there.
    func expectFiling(into id: FolderID, at path: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let name = "\(UUID()).pdf", document = try await library.addDocument(at: .inbox(name: name))
        _ = try await services.filer.move(document, to: id, subfolder: nil, name: name, kind: .filing, trigger: .user)
        #expect(library.paths().contains("\(path)/\(name)"), sourceLocation: sourceLocation)
    }
}

private let invalidName = FilingError.store(.other(EINVAL))

// MARK: Starter set

@Test func createsTheStarterSet() async throws {
    let folders = try Folders(), library = folders.library
    try FileManager.default.removeItem(at: library.inbox)
    // As another file system stores it.
    #expect(mkdir(library.url.path(percentEncoded: false) + "Beho\u{308}rden", 0o700) == 0)
    try library.addFolder("Auto")
    let file = try library.addFile("Auto/old.pdf"), content = try Data(contentsOf: file)
    let authorities = try folders.id("Behörden")

    try await folders.service.createStarterSet(.german)

    let created = Array(try folders.store.folders().dropFirst(2)), starters = StarterSet.folders(.german)
    #expect(created.map(\.path) == starters.map(\.name) && created.map(\.details) == starters.map(\.details))
    #expect(created.map(\.subfolderPerYear) == starters.map(\.subfolderPerYear) && created.allSatisfy(\.isActive))
    #expect(try created.allSatisfy { try $0.fileID == folders.id($0.path) })
    #expect(try library.files.entry(at: library.inbox)?.isDirectory == true)
    #expect(try library.files.list(library.url).count == 2 + 1 + 9)
    #expect(try folders.id("Behörden") == authorities && Data(contentsOf: file) == content)
    #expect(created.contains { $0.path.unicodeScalars.elementsEqual("Beh\u{F6}rden".unicodeScalars) })
    #expect(try await folders.service.refresh() == [])

    // A second time, for example after an interruption, adds nothing.
    let before = try folders.store.folders()
    try await folders.service.createStarterSet(.german)
    #expect(try folders.store.folders() == before)
}

@Test func createsNothingWithoutTheLibrary() async throws {
    let folders = try Folders(), library = folders.library
    try FileManager.default.moveItem(at: library.url, to: library.root.appending(path: "gone"))
    await #expect(throws: FilingError.store(.notFound)) { try await folders.service.createStarterSet(.english) }
    await #expect(throws: FilingError.store(.notFound)) { try await folders.service.refresh() }
    #expect(!FileManager.default.fileExists(atPath: library.url.path(percentEncoded: false)))
    #expect(try folders.paths() == ["A", "B"])
}

// MARK: Adding, changing and removing

@Test func addsAndChangesAFolder() async throws {
    let folders = try Folders(), service = folders.service
    let added = try await service.add(name: "Verein", details: "Beiträge", subfolderPerYear: true)
    #expect(try folders.store.folders().last == added)
    #expect(try added == Folder(
        id: added.id, path: "Verein", fileID: folders.id("Verein"), details: "Beiträge", subfolderPerYear: true, isActive: true))
    try await service.update(added.id, details: "Spenden", subfolderPerYear: false)
    #expect(try folders.folder(added.id).details == "Spenden" && !folders.folder(added.id).subfolderPerYear)
    let renamed = try await service.renameFolder(added.id, to: "Sport")
    #expect(renamed.path == "Sport" && renamed.fileID == added.fileID && renamed.details == "Spenden")
    try await folders.expectFiling(into: added.id, at: "Sport")
    let unknown = FolderID()
    await #expect(throws: FilingError.folderMissing(unknown)) { try await service.update(unknown, details: "", subfolderPerYear: false) }
    await #expect(throws: FilingError.folderMissing(unknown)) { try await service.deactivate(unknown) }
    await #expect(throws: FilingError.folderMissing(unknown)) { try await service.relocate(unknown, to: folders.library.url) }
}

@Test func refusesNamesThatCannotBeUsed() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFile("File")
    try FileManager.default.createSymbolicLink(at: library.url.appending(path: "Link"), withDestinationURL: library.root)
    let items = try library.files.list(library.url).count
    for name in ["", "a/b", "a:b", ".a", "..", " a", "a\nb", "NONE", "None"] {
        await #expect(throws: invalidName, "\(name)") {
            try await folders.service.add(name: name, details: "", subfolderPerYear: false)
        }
        await #expect(throws: invalidName, "\(name)") { try await folders.service.renameFolder(library.a.id, to: name) }
    }
    for name in ["A", "a", "_Inbox", "_inbox", "File", "Link"] {
        await #expect(throws: FilingError.nameTaken, "\(name)") {
            try await folders.service.add(name: name, details: "", subfolderPerYear: false)
        }
    }
    await #expect(throws: FilingError.nameTaken) { try await folders.service.renameFolder(library.a.id, to: "b") }
    // The folder in the list, before the app has noticed its new name.
    try library.moveByHand("A", to: "New")
    await #expect(throws: FilingError.nameTaken) {
        try await folders.service.add(name: "New", details: "", subfolderPerYear: false)
    }
    #expect(try folders.paths() == ["A", "B"] && library.files.list(library.url).count == items)
}

@Test func removesAFolderOnlyFromTheList() async throws {
    let folders = try Folders(), library = folders.library
    let id = try await folders.document(in: library.a), before = library.checksums()
    try await folders.service.deactivate(library.a.id)
    #expect(library.paths() == ["A/x.pdf"] && library.checksums() == before)
    #expect(try !folders.folder(library.a.id).isActive)
    try await folders.expectNoFiling(into: library.a.id)
    #expect(try await folders.service.refresh() == [])
    #expect(try !folders.folder(library.a.id).isActive)

    // Added again, it is the same folder, so its documents and what the app has learned stay with it.
    try library.moveByHand("A", to: "New")
    let again = try await folders.service.add(name: "New", details: "again", subfolderPerYear: true)
    #expect(again.id == library.a.id && again.isActive && again.details == "again" && again.subfolderPerYear)
    #expect(try folders.paths() == ["New", "B"])
    try library.expectConsistentIndex(folders.store, [id])
}

/// The user deleted it as well.
@Test func addsADeletedFolderAgain() async throws {
    let folders = try Folders(), library = folders.library
    try await folders.service.deactivate(library.a.id)
    try FileManager.default.removeItem(at: library.url.appending(path: "A"))
    let again = try await folders.service.add(name: "A", details: "", subfolderPerYear: false)
    #expect(try again.id == library.a.id && again.fileID == folders.id("A"))
    try await folders.expectFiling(into: again.id, at: "A")
}

// MARK: Changes in Finder

/// `Auto` to `auto` is a new name too, although most volumes find the folder under both.
@Test(arguments: ["Beho\u{308}rden", "a", "B/A", "NONE", "A\nneu "]) func takesOverAChangeFromFinder(path: String) async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    let ids = [try await folders.document(in: library.a), try await folders.document(in: nested)]
    let before = library.checksums()
    try library.moveByHand("A", to: path)
    if path != "a" { try await folders.expectNoFiling(into: library.a.id) }
    let after = library.paths()
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.paths() == [path, "B", "\(path)/N"])
    #expect(try folders.folder(library.a.id).path.unicodeScalars.elementsEqual(path.precomposedStringWithCanonicalMapping.unicodeScalars))
    try library.expectConsistentIndex(folders.store, ids)
    #expect(library.paths() == after && before.allSatisfy { library.checksums()[$0.key] == $0.value })
    try await folders.expectFiling(into: library.a.id, at: path.precomposedStringWithCanonicalMapping)
}

/// The user renamed the folder and made another one with the old name. Until the app has noticed,
/// nothing goes into the new one, and it is not renamed.
@Test func neverTakesANewFolderForTheRenamedOne() async throws {
    let folders = try Folders(), library = folders.library
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    try await folders.expectNoFiling(into: library.a.id)
    await #expect(throws: FilingError.folderMissing(library.a.id)) { try await folders.service.renameFolder(library.a.id, to: "D") }
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.paths() == ["C", "B"])
    try await folders.expectFiling(into: library.a.id, at: "C")
}

/// Each path leads to the directory of the other one until both are corrected in one step.
@Test(arguments: [false, true]) func correctsSwappedFolders(isOneInactive: Bool) async throws {
    let folders = try Folders(), library = folders.library
    let inA = try folders.addFolder("A/N"), inB = try folders.addFolder("B/N")
    var ids: [DocumentID] = []
    for folder in [library.a, library.b, inA, inB] { ids.append(try await folders.document(in: folder)) }
    let documents = try ids.map { try folders.store.document($0) }
    if isOneInactive { try await folders.service.deactivate(library.b.id) }
    for (old, new) in [("A", "T"), ("B", "A"), ("T", "B")] { try library.moveByHand(old, to: new) }
    try await folders.expectNoFiling(into: library.a.id)

    var calls = 0, seen: Set<[String]> = [try folders.paths()]
    // Stopped anywhere, all paths are the old ones or all are the new ones.
    while true {
        let power = Power(calls: calls)
        let stopped = try Folders(library, store: PoweredStore(base: folders.store, power: power))
        _ = try? await stopped.service.refresh()
        seen.insert(try folders.paths())
        if power.isOn { break }
        calls += 1
    }
    #expect(seen == [["A", "B", "A/N", "B/N"], ["B", "A", "B/N", "A/N"]])
    #expect(try folders.folder(library.b.id).isActive != isOneInactive)
    #expect(try ids.map { try folders.store.document($0) } == documents)
    try library.expectConsistentIndex(folders.store, ids)
    try await folders.expectFiling(into: library.a.id, at: "B")
}

/// The folder inside went its own way, and a new one has its old place.
@Test func followsANestedFolderOnItsOwn() async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    let inner = try folders.addFolder("A/N/M")
    let ids = [try await folders.document(in: nested), try await folders.document(in: inner)]
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    try library.moveByHand("C/N", to: "A/N")
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.paths() == ["C", "B", "A/N", "A/N/M"])
    try library.expectConsistentIndex(folders.store, ids)
}

/// What nobody can recognize is looked for in the closest folder around it.
@Test func movesUnknownItemsWithTheClosestFolder() async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    var inner = try folders.addFolder("A/N/M")
    inner.fileID = 4711
    try folders.store.save(inner)
    // Filed before `N` was in the list.
    let ids = [
        try await library.addDocument(at: .library(path: "A/N/x.pdf"), state: .filed),
        try await folders.document(in: library.a, "N/y.pdf"), try await folders.document(in: inner),
    ]
    try library.moveByHand("A/N", to: "D")
    try library.moveByHand("A", to: "C")
    #expect(try await folders.service.refresh() == [inner.id])
    #expect(try folders.paths() == ["C", "B", "D", "D/M"])
    #expect(try folders.store.document(ids[0])?.location == .folder(nested.id, path: "x.pdf"))
    try library.expectConsistentIndex(folders.store, ids)
    // It is where it was expected.
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.folder(inner.id).fileID == folders.id("D/M"))
}

enum Disappearance: CaseIterable, Sendable { case deleted, outside, trash, inbox }

@Test(arguments: Disappearance.allCases) func reportsAFolderThatIsGone(how: Disappearance) async throws {
    let folders = try Folders(), library = folders.library
    let id = try await folders.document(in: library.a), a = library.url.appending(path: "A")
    switch how {
    case .deleted: try FileManager.default.removeItem(at: a)
    case .outside: try FileManager.default.moveItem(at: a, to: library.root.appending(path: "A"))
    // iCloud Drive has its trash inside, and nobody would look for new documents there.
    case .trash:
        try library.addFolder(".Trash")
        try library.moveByHand("A", to: ".Trash/A")
    case .inbox: try library.moveByHand("A", to: "_Inbox/A")
    }
    let before = try folders.store.folders()
    #expect(try await folders.service.refresh() == [library.a.id])
    #expect(try folders.store.folders() == before)
    try await folders.expectNoFiling(into: library.a.id)
    #expect(try folders.store.document(id)?.location == .folder(library.a.id, path: "x.pdf"))
}

/// Two folders with one path would mix up their documents, so the one that is gone gives it up. It
/// is reported until the user locates or removes it.
@Test func keepsAskingForAFolderWhosePlaceIsTaken() async throws {
    let folders = try Folders(), library = folders.library
    let lost = try await folders.document(in: library.a), kept = try await folders.document(in: library.b, "y.pdf")
    try FileManager.default.moveItem(at: library.url.appending(path: "A"), to: library.root.appending(path: "A"))
    try library.moveByHand("B", to: "A")
    for _ in 1...2 { #expect(try await folders.service.refresh() == [library.a.id]) }
    let gone = try folders.folder(library.a.id)
    #expect(gone.path == "" && !gone.isActive && gone.lostPath == "A")
    #expect(try folders.folder(library.b.id).path == "A")
    try library.expectConsistentIndex(folders.store, [kept], folders: [try folders.folder(library.b.id)])
    try await folders.expectNoFiling(into: library.a.id)

    // It is back, but the app never adds a folder to the list on its own.
    try FileManager.default.moveItem(at: library.root.appending(path: "A"), to: library.url.appending(path: "C"))
    #expect(try await folders.service.refresh() == [library.a.id])
    let located = try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C"))
    #expect(try located == folders.folder(library.a.id) && located.path == "C" && located.isActive && located.lostPath == nil)
    #expect(try await folders.service.refresh() == [])
    try library.expectConsistentIndex(folders.store, [lost, kept])
}

/// Only the folder that the app has lost is offered, not the one that the user had removed.
@Test func forgetsAFolderThatTheUserRemoved() async throws {
    let folders = try Folders(), library = folders.library, c = try folders.addFolder("C")
    try await folders.service.deactivate(library.a.id)
    for name in ["A", "B"] { try FileManager.default.removeItem(at: library.url.appending(path: name)) }
    try library.moveByHand("C", to: "A")
    let d = try folders.addFolder("D")
    try library.moveByHand("D", to: "B")
    #expect(try await folders.service.refresh() == [library.b.id])
    #expect(try folders.folder(c.id).path == "A" && folders.folder(d.id).path == "B")
    #expect(try folders.folder(library.a.id).lostPath == nil && folders.folder(library.b.id).lostPath == "B")
    try await folders.service.deactivate(library.b.id)
    #expect(try await folders.service.refresh() == [])
}

/// iCloud can give a folder a new ID, and the user can create it again. What has the same name and
/// belongs to no other folder is the same folder.
@Test(arguments: [false, true]) func learnsTheNewIDOfAFolder(isKnown: Bool) async throws {
    let folders = try Folders(), library = folders.library
    var a = library.a
    a.fileID = isKnown ? 4711 : nil
    try folders.store.save(a)
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.folder(a.id).fileID == folders.id("A"))
    try library.moveByHand("A", to: "C")
    #expect(try await folders.service.refresh() == [])
    #expect(try folders.paths() == ["C", "B"])
}

/// Nobody can say if the folder is gone. The others are not held up as long as all are found.
@Test func changesNothingIfTheSearchIsIncomplete() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("Closed")
    let before = try folders.store.folders()
    try await library.withoutAccess(to: "Closed") { () async throws in
        try library.moveByHand("A", to: "B/A")
        try FileManager.default.moveItem(at: library.url.appending(path: "B"), to: library.root.appending(path: "B"))
        await #expect(throws: FilingError.store(.accessLost)) { try await folders.service.refresh() }
        #expect(try folders.store.folders() == before)
        try FileManager.default.moveItem(at: library.root.appending(path: "B"), to: library.url.appending(path: "B"))
        #expect(try await folders.service.refresh() == [])
        #expect(try folders.paths() == ["B/A", "B"])
    }
}

/// Looking at the whole library takes time and asks iCloud for folders.
@Test func searchesOnlyIfAFolderIsNotInItsPlace() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("Other")
    try library.files.makePlaceholder(library.url.appending(path: "Other"))
    let power = Power()
    let service = try Folders(library, store: PoweredStore(base: folders.store, power: power)).service
    #expect(try await service.refresh() == [])
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
    #expect(!power.calls.contains { $0.hasPrefix("finishCheck") })
}

/// Until recovery has settled a rename of the app, nobody knows which name counts.
@Test func waitsForRecovery() async throws {
    let folders = try Folders(), library = folders.library
    _ = try await folders.service.renameFolder(library.a.id, to: "C")
    let rename = try #require(try folders.store.entries(after: 0).first)
    try library.moveByHand("C", to: "A")
    let restarted = try library.restartedStore(), after = try Folders(library, store: restarted)
    await #expect(throws: FilingError.unfinished(rename.id)) { try await after.service.refresh() }
    #expect(try folders.paths() == ["C", "B"])
    #expect(try await after.services.recovery.run() == [.foundAtOldPlace(rename.id)])
    #expect(try await after.service.refresh() == [])

    let open = try folders.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "A"), target: .library(path: "D"), fileID: try folders.id("A"), size: 0, sha256: nil,
        undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
    await #expect(throws: FilingError.unfinished(open.id)) { try await folders.service.refresh() }
    await #expect(throws: FilingError.unfinished(open.id)) {
        try await folders.service.add(name: "D", details: "", subfolderPerYear: false)
    }
}

/// An index that is read before a rename and written after it would get the old path back.
@Test(.timeLimit(.minutes(1))) func neverUndoesARunningRename() async throws {
    let library = try TestLibrary(), (reached, signal) = AsyncStream.makeStream(of: Void.self)
    let (released, release) = AsyncStream.makeStream(of: Void.self)
    let files = TestFiles(beforeMove: { _, _ in
        signal.yield()
        for await _ in released { break }
    })
    let folders = try Folders(library, files: files)
    async let renamed = folders.service.renameFolder(library.a.id, to: "C")
    for await _ in reached { break }
    async let updated: Void = folders.service.update(library.a.id, details: "new", subfolderPerYear: false)
    async let missing = folders.service.refresh()
    try await Task.sleep(for: .milliseconds(50))
    release.yield()
    _ = try await (renamed, updated)
    #expect(try await missing == [])
    #expect(try folders.folder(library.a.id).path == "C" && folders.folder(library.a.id).details == "new")
}

// MARK: Locating

@Test func locatesAFolderOnlyWhereDocumentsCanBeFiled() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("_Inbox/Inside")
    try library.addFolder(".hidden")
    try library.addFolder("Invisible")
    #expect(chflags(library.url.path(percentEncoded: false) + "Invisible", UInt32(UF_HIDDEN)) == 0)
    try library.addFolder("NONE")
    try library.addFile("File")
    try FileManager.default.createDirectory(at: library.root.appending(path: "Outside"), withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: library.url.appending(path: "Link"), withDestinationURL: library.root)
    try FileManager.default.removeItem(at: library.url.appending(path: "A"))
    let before = try folders.store.folders(), root = library.url
    let refused: [(URL, FilingError)] = [
        (library.root.appending(path: "Outside"), invalidName), (root, invalidName), (root.appending(path: "../Outside"), invalidName),
        (library.inbox, invalidName), (root.appending(path: "_inbox/Inside"), invalidName),
        (root.appending(path: ".hidden"), invalidName), (root.appending(path: "Invisible"), invalidName),
        (root.appending(path: "NONE"), invalidName),
        (root.appending(path: "File"), .folderMissing(library.a.id)), (root.appending(path: "Link"), .folderMissing(library.a.id)),
        (root.appending(path: "Link/Outside"), .folderMissing(library.a.id)), (root.appending(path: "gone"), .folderMissing(library.a.id)),
        (root.appending(path: "B"), .nameTaken),
    ]
    for (url, error) in refused {
        await #expect(throws: error, "\(url.lastPathComponent)") { try await folders.service.relocate(library.a.id, to: url) }
    }
    #expect(try folders.store.folders() == before)
}

/// What was inside is looked for in the new place, unless it is somewhere else.
@Test func locatesAFolderWithEverythingInside() async throws {
    let folders = try Folders(), library = folders.library
    let nested = try folders.addFolder("A/N"), other = try folders.addFolder("A/M")
    // iCloud gave all of them new IDs, but not `M`.
    for var folder in [library.a, nested] {
        folder.fileID = 4711
        folder.path = folder.id == nested.id ? "A/N" : "A"
        try folders.store.save(folder)
    }
    let ids = [try await folders.document(in: library.a), try await folders.document(in: nested)]
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    try library.moveByHand("C/M", to: "A/M")
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).path == "C")
    #expect(try folders.paths() == ["C", "B", "C/N", "A/M"])
    #expect(try folders.folder(other.id).isActive && folders.folder(library.a.id).fileID == folders.id("C"))
    try library.expectConsistentIndex(folders.store, ids)
}

/// It is where the user had removed it from the list.
@Test func bringsBackARemovedFolder() async throws {
    let folders = try Folders(), library = folders.library
    try await folders.service.deactivate(library.a.id)
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "a")).path == "A")
    #expect(try folders.folder(library.a.id).isActive)
    try await folders.expectFiling(into: library.a.id, at: "A")
}
