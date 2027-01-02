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
    ///
    /// - Parameter unconfirmed: There is a folder in its place, but nobody knows if it is this one.
    func expectNoFiling(
        into id: FolderID, unconfirmed: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let error = unconfirmed ? FilingError.folderNotConfirmed(id) : .folderMissing(id)
        let name = "\(UUID()).pdf", document = try await library.addDocument(at: .inbox(name: name)), paths = library.paths()
        await #expect(throws: error, sourceLocation: sourceLocation) {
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

extension FolderCheck {
    fileprivate static let allFound = FolderCheck(missing: [], unchecked: [])
    fileprivate static func missing(_ ids: FolderID...) -> FolderCheck { FolderCheck(missing: ids, unchecked: []) }
    fileprivate static func unchecked(_ ids: FolderID...) -> FolderCheck { FolderCheck(missing: [], unchecked: ids) }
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

    #expect(try await folders.service.createStarterSet(.german) == .complete)

    let created = Array(try folders.store.folders().dropFirst(2)), starters = StarterSet.folders(.german)
    #expect(created.map(\.path) == starters.map(\.name) && created.map(\.details) == starters.map(\.details))
    #expect(created.map(\.subfolderPerYear) == starters.map(\.subfolderPerYear) && created.allSatisfy(\.isActive))
    #expect(try created.allSatisfy { try $0.fileID == folders.id($0.path) })
    #expect(try library.files.entry(at: library.inbox)?.isDirectory == true)
    #expect(try library.files.list(library.url).count == 2 + 1 + 9)
    #expect(try folders.id("Behörden") == authorities && Data(contentsOf: file) == content)
    #expect(created.contains { $0.path.unicodeScalars.elementsEqual("Beh\u{F6}rden".unicodeScalars) })
    #expect(try await folders.service.refresh() == .allFound)

    // A second time, for example after an interruption, adds nothing.
    let before = try folders.store.folders()
    #expect(try await folders.service.createStarterSet(.german) == .complete)
    #expect(try folders.store.folders() == before)
}

/// It completes a set that was interrupted, and repairs nothing that the user has changed since.
@Test func aSecondStarterSetRespectsTheUser() async throws {
    let folders = try Folders(), library = folders.library
    _ = try await folders.service.createStarterSet(.german)
    let removed = try #require(try folders.store.folders().first { $0.path == "Auto" })
    let deleted = try #require(try folders.store.folders().first { $0.path == "Wohnen" })
    try await folders.service.deactivate(removed.id)
    try FileManager.default.removeItem(at: library.url.appending(path: "Wohnen"))
    let before = try folders.store.folders()
    #expect(try await folders.service.createStarterSet(.german) == .complete)
    #expect(try folders.store.folders() == before)
    #expect(try library.files.entry(at: library.url.appending(path: "Wohnen")) == nil)
    #expect(try await folders.service.refresh() == .missing(deleted.id))

    // Another folder has the place of the one that is gone.
    try library.moveByHand("B", to: "Wohnen")
    try await folders.service.deactivate(library.a.id)
    #expect(try await folders.service.refresh() == .missing(deleted.id))
    try library.moveByHand("Wohnen", to: "B")
    #expect(try await folders.service.refresh() == .missing(deleted.id))
    #expect(try await folders.service.createStarterSet(.german) == .complete)
    #expect(try library.files.entry(at: library.url.appending(path: "Wohnen")) == nil)
}

@Test func aFileDoesNotStopTheStarterSet() async throws {
    let folders = try Folders(), library = folders.library
    let file = try library.addFile("Bank & Finanzen"), content = try Data(contentsOf: file)
    for _ in 1...2 {
        #expect(try await folders.service.createStarterSet(.german) == StarterSetGaps(taken: ["Bank & Finanzen"], waiting: []))
        #expect(try folders.store.folders().count == 2 + 8)
    }
    #expect(try Data(contentsOf: file) == content)
}

/// Nobody knows yet if the folder has this name again after a restart of the Mac. That is not a file
/// in the way, and the next run adds the folder.
@Test func namesAStarterFolderThatHasToWait() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFile("Bank & Finanzen")
    _ = try await folders.service.renameFolder(library.a.id, to: "Auto")
    _ = try await folders.service.renameFolder(library.a.id, to: "C")
    let after = try Folders(library, store: try library.restartedStore())
    let gaps = StarterSetGaps(taken: ["Bank & Finanzen"], waiting: ["Auto"])
    #expect(try await after.service.createStarterSet(.german) == gaps)
    #expect(try await after.services.recovery.run() == [])
    #expect(try await after.service.createStarterSet(.german) == StarterSetGaps(taken: ["Bank & Finanzen"], waiting: []))
    #expect(try folders.paths().contains("Auto"))
}

@Test func createsNothingWithoutTheLibrary() async throws {
    let folders = try Folders(), library = folders.library
    try FileManager.default.moveItem(at: library.url, to: library.root.appending(path: "gone"))
    await #expect(throws: FilingError.store(.notFound)) { _ = try await folders.service.createStarterSet(.english) }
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
    #expect(try await folders.service.refresh() == .allFound)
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
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.paths() == [path, "B", "\(path)/N"])
    #expect(try folders.folder(library.a.id).path.unicodeScalars.elementsEqual(path.precomposedStringWithCanonicalMapping.unicodeScalars))
    try library.expectConsistentIndex(folders.store, ids)
    #expect(library.paths() == after && before.allSatisfy { library.checksums()[$0.key] == $0.value })
    try await folders.expectFiling(into: library.a.id, at: path.precomposedStringWithCanonicalMapping)
}

/// The user renamed the folder and made another one with the old name. That looks the same as a
/// restored library, in which an old file ID belongs to another folder. So the user decides.
@Test func neverTakesANewFolderForTheRenamedOne() async throws {
    let folders = try Folders(), library = folders.library
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    for _ in 1...2 {
        try await folders.expectNoFiling(into: library.a.id, unconfirmed: true)
        await #expect(throws: FilingError.folderNotConfirmed(library.a.id)) {
            try await folders.service.renameFolder(library.a.id, to: "D")
        }
        #expect(try await folders.service.refresh() == .unchecked(library.a.id))
        #expect(try folders.paths() == ["A", "B"])
    }
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).lost == [])
    #expect(try await folders.service.refresh() == .allFound)
    try await folders.expectFiling(into: library.a.id, at: "C")
}

/// A restored library has new file IDs, and an old one can belong to another folder now.
@Test func doesNotFollowAReusedID() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("Holiday")
    var a = try folders.folder(library.a.id)
    a.fileID = try folders.id("Holiday")
    try folders.store.save(a)
    #expect(try await folders.service.refresh() == .unchecked(a.id))
    #expect(try folders.folder(a.id) == a)
    try await folders.expectNoFiling(into: a.id, unconfirmed: true)
    #expect(try await folders.service.relocate(a.id, to: library.url.appending(path: "A")).folder.fileID == folders.id("A"))
    #expect(try await folders.service.refresh() == .allFound)
    try await folders.expectFiling(into: a.id, at: "A")
}

/// All IDs have shifted by one, so most directories have the old ID of another folder in the list.
@Test(arguments: [false, true]) func confirmsARestoredLibrary(isReversed: Bool) async throws {
    let folders = try Folders(), library = folders.library, c = try folders.addFolder("C")
    let ids = [library.a.id, library.b.id, c.id], new = [4711, try folders.id("A"), try folders.id("B")]
    for (id, fileID) in zip(ids, new) {
        var folder = try folders.folder(id)
        folder.fileID = fileID
        try folders.store.save(folder)
    }
    let before = try folders.store.folders()
    #expect(try await folders.service.refresh() == FolderCheck(missing: [], unchecked: ids))
    #expect(try folders.store.folders() == before)
    var confirmed: [FolderID] = []
    for id in isReversed ? ids.reversed() : ids {
        let path = try folders.folder(id).path
        #expect(try await folders.service.relocate(id, to: library.url.appending(path: path)).lost == [])
        confirmed.append(id)
        // The ID of `A` exists nowhere. As soon as no other folder claims what is in its place, that is `A`.
        if confirmed.contains(library.b.id) { confirmed.append(library.a.id) }
        #expect(try await folders.service.refresh() == FolderCheck(missing: [], unchecked: ids.filter { !confirmed.contains($0) }))
    }
    for (id, path) in zip(ids, ["A", "B", "C"]) { try await folders.expectFiling(into: id, at: path) }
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

/// The user has confirmed `A`, so its ID does not belong to `B` anymore, although `B` has it in the
/// index, and `C` has the place of `B` now.
@Test func neverPutsTwoFoldersIntoOneDirectory() async throws {
    let folders = try Folders(), library = folders.library, c = try folders.addFolder("C")
    var b = try folders.folder(library.b.id)
    b.fileID = try folders.id("A")
    try folders.store.save(b)
    try FileManager.default.removeItem(at: library.url.appending(path: "B"))
    try library.moveByHand("C", to: "B")
    #expect(try await folders.service.refresh() == .unchecked(b.id, c.id))
    #expect(try folders.paths() == ["A", "B", "C"])
    try await folders.expectFiling(into: library.a.id, at: "A")
    try await folders.expectNoFiling(into: b.id)
    // The user says that `B` is gone.
    try await folders.service.deactivate(b.id)
    #expect(try await folders.service.refresh() == .allFound)
    try await folders.expectFiling(into: c.id, at: "B")
}

/// The folder inside went its own way, and a new one has its old place.
@Test func followsANestedFolderOnItsOwn() async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    let inner = try folders.addFolder("A/N/M")
    let ids = [try await folders.document(in: nested), try await folders.document(in: inner)]
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    try library.moveByHand("C/N", to: "A/N")
    #expect(try await folders.service.refresh() == .unchecked(library.a.id))
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).lost == [])
    #expect(try folders.paths() == ["C", "B", "A/N", "A/N/M"])
    try library.expectConsistentIndex(folders.store, ids)
}

/// Nobody knows which `A` is the right one, so the same is true for what was inside: a restored
/// library can have given the ID of `N` to another folder.
@Test(arguments: ["C/N", "C/M", "D"]) func asksForAFolderInsideAnUnconfirmedOne(path: String) async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    let id = try await folders.document(in: nested)
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    if path != "C/N" { try library.moveByHand("C/N", to: path) }
    for _ in 1...2 {
        #expect(try await folders.service.refresh() == .unchecked(library.a.id, nested.id))
        #expect(try folders.paths() == ["A", "B", "A/N"])
        try await folders.expectNoFiling(into: nested.id)
    }
    // As soon as the user has answered for the outer one, the other one is certain.
    _ = try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C"))
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.paths() == ["C", "B", path])
    try library.expectConsistentIndex(folders.store, [id])
}

/// The same if the ID of the outer one is nowhere, but not everything can be searched.
@Test(arguments: Closed.allCases) func asksForAFolderInsideOneThatCannotBeChecked(closed: Closed) async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    var a = try folders.folder(library.a.id)
    a.fileID = 4711
    try folders.store.save(a)
    try library.moveByHand("A/N", to: "D")
    try await closed.around(library) { () async throws in
        #expect(try await folders.service.refresh() == .unchecked(a.id, nested.id))
        #expect(try folders.paths() == ["A", "B", "A/N"])
    }
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.paths() == ["A", "B", "D"])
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
    // It is where it was expected.
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.paths() == ["C", "B", "D", "D/M"])
    #expect(try folders.store.document(ids[0])?.location == .folder(nested.id, path: "x.pdf"))
    try library.expectConsistentIndex(folders.store, ids)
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
    #expect(try await folders.service.refresh() == .missing(library.a.id))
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
    for _ in 1...2 { #expect(try await folders.service.refresh() == .missing(library.a.id)) }
    let gone = try folders.folder(library.a.id)
    #expect(gone.path == "" && !gone.isActive && gone.lostPath == "A")
    #expect(try folders.folder(library.b.id).path == "A")
    try library.expectConsistentIndex(folders.store, [kept], folders: [try folders.folder(library.b.id)])
    try await folders.expectNoFiling(into: library.a.id)

    // It is back, but the app never adds a folder to the list on its own.
    try FileManager.default.moveItem(at: library.root.appending(path: "A"), to: library.url.appending(path: "C"))
    #expect(try await folders.service.refresh() == .missing(library.a.id))
    let located = try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).folder
    #expect(try located == folders.folder(library.a.id) && located.path == "C" && located.isActive && located.lostPath == nil)
    #expect(try await folders.service.refresh() == .allFound)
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
    #expect(try await folders.service.refresh() == .missing(library.b.id))
    #expect(try folders.folder(c.id).path == "A" && folders.folder(d.id).path == "B")
    #expect(try folders.folder(library.a.id).lostPath == nil && folders.folder(library.b.id).lostPath == "B")
    try await folders.service.deactivate(library.b.id)
    #expect(try await folders.service.refresh() == .allFound)
}

/// iCloud can give a folder a new ID, and the user can create it again. What has the same name and
/// belongs to no other folder is the same folder.
@Test(arguments: [false, true]) func learnsTheNewIDOfAFolder(isKnown: Bool) async throws {
    let folders = try Folders(), library = folders.library
    var a = library.a
    a.fileID = isKnown ? 4711 : nil
    try folders.store.save(a)
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.folder(a.id).fileID == folders.id("A"))
    try library.moveByHand("A", to: "C")
    #expect(try await folders.service.refresh() == .allFound)
    #expect(try folders.paths() == ["C", "B"])
}

// MARK: Folders that cannot be searched

/// What keeps the app from searching everything.
enum Closed: CaseIterable, Sendable {
    case withoutAccess, onlyInICloud

    /// Two more folders, which have nothing to do with those in the list.
    fileprivate func around(_ library: TestLibrary, _ work: () async throws -> Void) async throws {
        for name in ["Closed", "Closed 2"] { try library.addFolder(name) }
        switch self {
        case .withoutAccess: try await library.withoutAccess(to: "Closed", work)
        case .onlyInICloud:
            for name in ["Closed", "Closed 2"] { try library.files.makePlaceholder(library.url.appending(path: name)) }
            try await work()
            library.files.state.withLock { $0.placeholders = [] }
        }
    }
}

/// Nobody can say if the folder is gone, but that does not matter for the others.
@Test(arguments: Closed.allCases) func takesOverWhatItFoundInAnIncompleteSearch(closed: Closed) async throws {
    let folders = try Folders(), library = folders.library, a = library.a.id
    try await closed.around(library) { () async throws in
        try FileManager.default.removeItem(at: library.url.appending(path: "A"))
        try library.moveByHand("B", to: "C")
        for _ in 1...2 {
            #expect(try await folders.service.refresh() == .unchecked(a))
            #expect(try folders.paths() == ["A", "C"] && folders.folder(a).isActive)
        }
        try await folders.expectFiling(into: library.b.id, at: "C")
        try await folders.expectNoFiling(into: a)
    }
    #expect(try await folders.service.refresh() == .missing(a))
}

/// The folder is in its place, but with another ID. The own one could be where nobody can look, so
/// only the user can say that this is the right folder.
@Test(arguments: Closed.allCases) func confirmsAFolderWithAnotherID(closed: Closed) async throws {
    let folders = try Folders(), library = folders.library
    var a = try folders.folder(library.a.id)
    a.fileID = 4711
    try folders.store.save(a)
    try await closed.around(library) { () async throws in
        #expect(try await folders.service.refresh() == .unchecked(a.id))
        try await folders.expectNoFiling(into: a.id, unconfirmed: true)
        await #expect(throws: FilingError.folderNotConfirmed(a.id)) { try await folders.service.renameFolder(a.id, to: "D") }
        try await folders.expectFiling(into: library.b.id, at: "B")
        #expect(try folders.folder(a.id) == a)

        let (folder, lost) = try await folders.service.relocate(a.id, to: library.url.appending(path: "A"))
        #expect(try folder.path == "A" && folder.fileID == folders.id("A") && lost == [])
        #expect(try await folders.service.refresh() == .allFound)
        try await folders.expectFiling(into: a.id, at: "A")
    }
}

/// The answer of the user is needed, and an open entry would block it. So recovery does not wait, not
/// even for iCloud.
@Test(arguments: Closed.allCases) func recoveryDoesNotWaitForAnUnconfirmedFolder(closed: Closed) async throws {
    let folders = try Folders(), library = folders.library, id = try await library.addDocument()
    var a = try folders.folder(library.a.id)
    a.fileID = 4711
    try folders.store.save(a)
    try await closed.around(library) { () async throws in
        let move = try library.plan(id, to: .folder(a.id, path: "x.pdf"))
        #expect(try await folders.services.recovery.run() == [.leftInPlace(move.id)])
        #expect(try folders.store.document(id)?.state == .review && library.paths() == ["_Inbox/Scan 1.pdf"])
        let rename = try folders.store.append(JournalEntry(
            id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: a.id,
            source: .library(path: "A"), target: .library(path: "D"), fileID: try folders.id("A"), size: 0, sha256: nil,
            undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
        #expect(try await folders.services.recovery.run() == [.leftInPlace(rename.id)])
        _ = try await folders.service.relocate(a.id, to: library.url.appending(path: "A"))
        try await folders.expectFiling(into: a.id, at: "A")
    }
}

/// `B` has the place of a folder that nobody can look for, and `C` the one of `B`.
@Test func leavesAFolderThatOthersAreInTheWayOf() async throws {
    let folders = try Folders(), library = folders.library
    let c = try folders.addFolder("C"), d = try folders.addFolder("D"), nested = try folders.addFolder("D/N")
    try library.addFolder("Closed")
    try await library.withoutAccess(to: "Closed") { () async throws in
        for name in ["A", "D/N"] { try FileManager.default.removeItem(at: library.url.appending(path: name)) }
        for (old, new) in [("B", "A"), ("C", "B"), ("D", "E")] { try library.moveByHand(old, to: new) }
        #expect(try await folders.service.refresh() == .unchecked(library.a.id, library.b.id, c.id, nested.id))
        #expect(try folders.paths() == ["A", "B", "C", "E", "E/N"])
        try await folders.expectFiling(into: d.id, at: "E")
        for id in [library.a.id, library.b.id] { try await folders.expectNoFiling(into: id) }
        // The error names the folder that has to be settled first.
        await #expect(throws: FilingError.folderNotConfirmed(library.a.id)) {
            try await folders.service.relocate(library.b.id, to: library.url.appending(path: "A"))
        }
    }
    #expect(try await folders.service.refresh() == .missing(library.a.id, nested.id))
    #expect(try folders.paths() == ["", "A", "B", "E", "E/N"])
}

@Test func namesTheFolderThatIsInTheWay() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("P")
    let nested = try folders.addFolder("P/N")
    try library.addFolder("Closed")
    try await library.withoutAccess(to: "Closed") { () async throws in
        try FileManager.default.removeItem(at: library.url.appending(path: "P"))
        try library.moveByHand("A", to: "P")
        #expect(try await folders.service.refresh() == .unchecked(library.a.id, nested.id))
        await #expect(throws: FilingError.folderNotConfirmed(nested.id)) {
            try await folders.service.relocate(library.a.id, to: library.url.appending(path: "P"))
        }
        #expect(try folders.paths() == ["A", "B", "P/N"])
        try await folders.service.deactivate(nested.id)
        #expect(try await folders.service.refresh() == .allFound)
        #expect(try folders.folder(library.a.id).path == "P")
    }
}

/// The folder in the list is itself where nobody can look.
@Test func refreshesNextToAFolderInsideAClosedOne() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("P")
    let nested = try folders.addFolder("P/N")
    try library.moveByHand("B", to: "C")
    try await library.withoutAccess(to: "P") { () async throws in
        #expect(try await folders.service.refresh() == .unchecked(nested.id))
        #expect(try folders.paths() == ["A", "C", "P/N"])
        try await folders.expectFiling(into: library.b.id, at: "C")
    }
    #expect(try await folders.service.refresh() == .allFound)
}

/// Nobody would look for documents in a hidden folder, so the app does not ask iCloud for one.
@Test func doesNotAskForHiddenFolders() async throws {
    let folders = try Folders(), library = folders.library
    for name in [".Trash", "Cloud"] {
        try library.addFolder(name)
        try library.files.makePlaceholder(library.url.appending(path: name))
    }
    try FileManager.default.removeItem(at: library.url.appending(path: "A"))
    #expect(try await folders.service.refresh() == .unchecked(library.a.id))
    #expect(library.files.state.withLock { Set($0.downloads.map(\.lastPathComponent)) } == ["Cloud"])
}

/// Looking at the whole library takes time and asks iCloud for folders.
@Test func searchesOnlyIfAFolderIsNotInItsPlace() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("Other")
    try library.files.makePlaceholder(library.url.appending(path: "Other"))
    let power = Power()
    let service = try Folders(library, store: PoweredStore(base: folders.store, power: power)).service
    #expect(try await service.refresh() == .allFound)
    #expect(library.files.state.withLock { $0.downloads.isEmpty })
    #expect(!power.calls.contains { $0.hasPrefix("finishCheck") })
}

/// Until recovery has looked at a rename of the app, nobody knows which name counts. That matters
/// only for this folder and for what is inside.
@Test func aRenameThatIsNotCheckedHoldsUpOnlyItsFolder() async throws {
    let folders = try Folders(), library = folders.library, nested = try folders.addFolder("A/N")
    _ = try await folders.service.renameFolder(library.a.id, to: "C")
    let rename = try #require(try folders.store.entries(after: 0).first)
    let after = try Folders(library, store: try library.restartedStore())
    for (old, new) in [("C", "A"), ("B", "D")] { try library.moveByHand(old, to: new) }
    await #expect(throws: FilingError.unfinished(rename.id)) {
        try await after.service.add(name: "A", details: "", subfolderPerYear: false)
    }
    #expect(try await after.service.add(name: "New", details: "", subfolderPerYear: false).path == "New")
    await #expect(throws: FilingError.unfinished(rename.id)) {
        try await after.service.relocate(library.b.id, to: library.url.appending(path: "A/N"))
    }
    #expect(try await after.service.refresh() == .unchecked(library.a.id, nested.id))
    #expect(try folders.paths() == ["C", "D", "C/N", "New"])
    try await folders.expectFiling(into: library.b.id, at: "D")

    #expect(try await after.services.recovery.run() == [.foundAtOldPlace(rename.id)])
    #expect(try await after.service.refresh() == .allFound)
    #expect(try folders.paths() == ["A", "D", "A/N", "New"])
}

/// The user knows where the folder is, so recovery does not have to look anymore.
@Test func locatingAFolderSettlesItsRename() async throws {
    let folders = try Folders(), library = folders.library
    _ = try await folders.service.renameFolder(library.a.id, to: "C")
    let store = try library.restartedStore(), after = try Folders(library, store: store)
    try library.moveByHand("C", to: "A")
    #expect(try await after.service.relocate(library.a.id, to: library.url.appending(path: "A")).folder.path == "A")
    #expect(try store.entriesToCheck().isEmpty)
    #expect(try await after.services.recovery.run() == [])
    #expect(try await after.service.refresh() == .allFound)
}

/// The folder around it cannot be read, so recovery has to leave the rename open.
@Test func worksNextToARenameThatCannotBeChecked() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("P")
    let nested = try folders.addFolder("P/N")
    _ = try await folders.service.renameFolder(nested.id, to: "M")
    let after = try Folders(library, store: try library.restartedStore())
    try await library.withoutAccess(to: "P") { () async throws in
        #expect(try await after.services.recovery.run() == [])
        _ = try await after.service.add(name: "New", details: "", subfolderPerYear: false)
        _ = try await after.service.relocate(library.a.id, to: library.url.appending(path: "A"))
        #expect(try await after.service.refresh() == .unchecked(nested.id))
    }
    #expect(try await after.services.recovery.run() == [])
    #expect(try await after.service.refresh() == .allFound)
}

@Test func waitsForAnInterruptedRename() async throws {
    let folders = try Folders(), library = folders.library
    let open = try folders.store.append(JournalEntry(
        id: JournalID(), sequence: 0, kind: .folderRename, trigger: .user, documentID: nil, folderID: library.a.id,
        source: .library(path: "A"), target: .library(path: "D"), fileID: try folders.id("A"), size: 0, sha256: nil,
        undoes: nil, state: .planned, createdAt: Date(), finishedAt: nil))
    await #expect(throws: FilingError.unfinished(open.id)) { try await folders.service.refresh() }
    await #expect(throws: FilingError.unfinished(open.id)) {
        try await folders.service.add(name: "E", details: "", subfolderPerYear: false)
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
    #expect(try await missing == .allFound)
    #expect(try folders.folder(library.a.id).path == "C" && folders.folder(library.a.id).details == "new")
}

// MARK: Locating

@Test func locatesAFolderOnlyWhereDocumentsCanBeFiled() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("_Inbox/Inside")
    try library.addFolder(".hidden")
    try library.addFolder("Invisible")
    try library.addFolder("Invisible/Inside")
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
        (root.appending(path: "Invisible/Inside"), invalidName),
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
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).folder.path == "C")
    #expect(try folders.paths() == ["C", "B", "C/N", "A/M"])
    #expect(try folders.folder(other.id).isActive && folders.folder(library.a.id).fileID == folders.id("C"))
    try library.expectConsistentIndex(folders.store, ids)
}

/// It is where the user had removed it from the list.
@Test func bringsBackARemovedFolder() async throws {
    let folders = try Folders(), library = folders.library
    try await folders.service.deactivate(library.a.id)
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "a")).folder.path == "A")
    #expect(try folders.folder(library.a.id).isActive)
    try await folders.expectFiling(into: library.a.id, at: "A")
}

/// Folders inside the chosen one, as iCloud leaves them: with new IDs.
@Test func locatingKeepsTheFoldersInside() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("P")
    let kept = try folders.addFolder("P/N"), gone = try folders.addFolder("P/M"), other = try folders.addFolder("P/O")
    for (index, var folder) in [kept, gone].enumerated() {
        folder.fileID = UInt64(4711 + index)
        try folders.store.save(folder)
    }
    let id = try await folders.document(in: kept)
    try FileManager.default.removeItem(at: library.url.appending(path: "P/M"))
    try library.moveByHand("P/O", to: "O")
    let (folder, lost) = try await folders.service.relocate(library.a.id, to: library.url.appending(path: "P"))
    #expect(folder.path == "P" && lost == [gone.id])
    #expect(try folders.paths() == ["P", "B", "P/N", "", "O"])
    #expect(try folders.folder(kept.id).isActive && folders.folder(other.id).isActive && folders.folder(gone.id).lostPath == "P/M")
    try library.expectConsistentIndex(folders.store, [id], folders: [kept])
    #expect(try await folders.service.refresh() == .missing(gone.id))
}

/// Each one is in the place that the index has for the other one, and no ID says so.
@Test func locatesTwoUnconfirmedFolders() async throws {
    let folders = try Folders(), library = folders.library
    try library.addFolder("Holiday")
    for (id, fileID) in [(library.a.id, 4711), (library.b.id, try folders.id("Holiday"))] {
        var folder = try folders.folder(id)
        folder.fileID = fileID
        try folders.store.save(folder)
    }
    #expect(try await folders.service.refresh() == .unchecked(library.b.id))
    var a = try folders.folder(library.a.id)
    a.fileID = 4711
    try folders.store.save(a)

    let (folder, lost) = try await folders.service.relocate(library.a.id, to: library.url.appending(path: "B"))
    #expect(folder.path == "B" && lost == [library.b.id])
    // Its ID belongs to a folder that the user did not name, so the app does not follow it.
    let waiting = try folders.folder(library.b.id)
    #expect(try !waiting.isActive && waiting.path == "" && waiting.lostPath == "B" && waiting.fileID == folders.id("Holiday"))
    #expect(try await folders.service.refresh() == .missing(library.b.id))
    #expect(try await folders.service.relocate(library.b.id, to: library.url.appending(path: "A")).lost == [])
    #expect(try await folders.service.refresh() == .allFound)
    try await folders.expectFiling(into: library.a.id, at: "B")
    try await folders.expectFiling(into: library.b.id, at: "A")
}

/// Whatever file IDs the index has for three folders, and wherever they really are: answering for
/// each of them settles everything.
@Test(arguments: [false, true]) func everyAnswerOfTheUserIsPossible(isSearchComplete: Bool) async throws {
    let folders = try Folders(), library = folders.library, c = try folders.addFolder("C")
    let ids = [library.a.id, library.b.id, c.id], names = ["A", "B", "C"], real = try names.map(folders.id)
    let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
    try library.addFolder("Closed")
    if !isSearchComplete { library.files.state.withLock { _ = $0.unreadable.insert("Closed") } }
    var settled = 0
    /// 3 is an ID that no folder has.
    for known in (0..<64).map({ [$0 / 16, $0 / 4 % 4, $0 % 4] }) where Set(known.filter { $0 < 3 }).count == known.count(where: { $0 < 3 }) {
        for places in orders {
            for (index, id) in ids.enumerated() {
                let fileID = known[index] < 3 ? real[known[index]] : UInt64(4711 + index)
                try folders.store.save(Folder(
                    id: id, path: names[index], fileID: fileID, details: "", subfolderPerYear: false, isActive: true))
            }
            let open = try await folders.service.refresh().unchecked, found = try folders.paths()
            // The app asks only about the others.
            guard ids.indices.allSatisfy({ open.contains(ids[$0]) || found[$0] == names[places[$0]] }) else { continue }
            settled += 1
            for _ in 1...4 {
                for (index, id) in ids.enumerated() {
                    let folder = try folders.folder(id)
                    if folder.path == names[places[index]], folder.fileID == real[places[index]] { continue }
                    _ = try? await folders.service.relocate(id, to: library.url.appending(path: names[places[index]]))
                }
            }
            #expect(try await folders.service.refresh() == .allFound, "\(known) \(places)")
            #expect(try folders.paths() == places.map { names[$0] }, "\(known) \(places)")
        }
    }
    #expect(settled > 50)
}

/// Both the old and the new place have a folder with this name, and no ID tells which one is right.
@Test func locatingTakesUnknownFoldersAlong() async throws {
    let folders = try Folders(), library = folders.library
    var nested = try folders.addFolder("A/N")
    nested.fileID = 4711
    try folders.store.save(nested)
    try library.moveByHand("A", to: "C")
    for path in ["A", "A/N"] { try library.addFolder(path) }
    #expect(try await folders.service.relocate(library.a.id, to: library.url.appending(path: "C")).lost == [])
    #expect(try folders.paths() == ["C", "B", "C/N"])
}

/// The model sees names on one line, so it could not tell these two apart.
@Test func refusesNamesThatLookTheSame() async throws {
    let folders = try Folders(), library = folders.library
    try library.moveByHand("A", to: "My  car ")
    #expect(try await folders.service.refresh() == .allFound)
    await #expect(throws: FilingError.nameTaken) { try await folders.service.renameFolder(library.b.id, to: "my car") }
    try library.addFolder("My CAR")
    await #expect(throws: FilingError.nameTaken) {
        try await folders.service.relocate(library.b.id, to: library.url.appending(path: "My CAR"))
    }
    #expect(try folders.paths() == ["My  car ", "B"])
    // The folder itself can get the better name.
    try FileManager.default.removeItem(at: library.url.appending(path: "My CAR"))
    #expect(try await folders.service.renameFolder(library.a.id, to: "My car").path == "My car")
}
