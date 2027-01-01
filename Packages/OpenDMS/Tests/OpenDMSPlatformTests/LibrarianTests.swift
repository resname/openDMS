import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// The comparison never reads text.
struct NoReader: TextRecognizer {
    func recognize(_ file: URL) async throws -> [PageText] {
        Issue.record("was asked")
        return []
    }
}

/// A library whose folders have their file IDs in the index, with documents that are filed.
private struct Scene {
    let library: TestLibrary
    let services: Services
    let folders: FolderService
    let librarian: Librarian
    var store: SQLiteStore { library.store }

    init(_ library: TestLibrary? = nil, files: (any FileStore)? = nil, store: (any Store)? = nil) throws {
        self.library = try library ?? TestLibrary()
        let files = files ?? self.library.files, store = store ?? self.library.store, roots = self.library.roots
        services = self.library.services(files: files, store: store)
        folders = FolderService(files: files, store: store, roots: roots, filer: services.filer)
        librarian = Librarian(files: files, store: store, roots: roots, filer: services.filer, recognizer: NoReader(), clock: self.library.tick)
        guard library == nil else { return }
        for folder in [self.library.a, self.library.b] { try learnID(of: folder) }
    }

    func learnID(of folder: Folder) throws {
        var folder = folder
        folder.fileID = try entry(folder.path).fileID
        try store.save(folder)
    }

    func addFolder(_ path: String) throws -> Folder {
        try library.addFolder(path)
        let folder = Folder(id: FolderID(), path: path, fileID: nil, details: "", subfolderPerYear: false, isActive: true)
        try learnID(of: folder)
        return folder
    }

    func entry(_ path: String) throws -> FileEntry { try #require(try library.files.entry(at: library.url.appending(path: path))) }
    func document(_ id: DocumentID) throws -> Document { try #require(try store.document(id)) }
    func add(_ path: String, in folder: Folder? = nil, _ content: String? = nil) async throws -> DocumentID {
        try await library.addDocument(at: .folder((folder ?? library.a).id, path: path), content: content, state: .filed)
    }

    /// The file of the document, as the index has it.
    func path(of id: DocumentID) throws -> String {
        let url = try #require(library.roots.url(for: try document(id).location, folders: try store.folders()))
        return String(url.path(percentEncoded: false).dropFirst(library.url.path(percentEncoded: false).count))
            .precomposedStringWithCanonicalMapping
    }

    /// The same content in a new file, as iCloud or a backup leaves it.
    func renewID(_ path: String) throws {
        let file = library.url.appending(path: path), id = try entry(path).fileID
        try Data(contentsOf: file).write(to: file, options: .atomic)
        #expect(try entry(path).fileID != id)
    }

    func takeOut(_ path: String) throws {
        try FileManager.default.moveItem(at: library.url.appending(path: path), to: library.root.appending(path: "kept.pdf"))
    }
    func bringBack(to path: String) throws {
        try FileManager.default.moveItem(at: library.root.appending(path: "kept.pdf"), to: library.url.appending(path: path))
    }

    /// Compares and checks that only the index can have changed, and that no content was asked for.
    func compare(sourceLocation: SourceLocation = #_sourceLocation) async throws -> ComparisonReport {
        let paths = library.paths(), checksums = library.checksums()
        let result = try await librarian.compare()
        #expect(library.paths() == paths && library.checksums() == checksums, sourceLocation: sourceLocation)
        for url in library.files.state.withLock({ $0.downloads }) {
            #expect(try library.files.entry(at: url)?.isDirectory == true, sourceLocation: sourceLocation)
        }
        return result
    }
}

// MARK: Changes in Finder

@Test(arguments: ["A/y.pdf", "B/x.pdf", "A/2025/x.pdf", "Other/Deep/x.pdf", "x.pdf", "A/X.PDF", "A/Beho\u{308}rde.pdf", "A/x.txt"])
func followsADocument(path: String) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), other = try await scene.add("other.pdf")
    for folder in ["A/2025", "Other", "Other/Deep"] { try library.addFolder(folder) }
    #expect(try await scene.compare() == ComparisonReport())
    let before = try scene.document(id), untouched = try scene.document(other)
    try library.moveByHand("A/x.pdf", to: path)
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    var expected = before
    let place: Location = switch path {
    case "B/x.pdf": .folder(library.b.id, path: "x.pdf")
    case "Other/Deep/x.pdf", "x.pdf": .library(path: path)
    default: .folder(library.a.id, path: String(path.dropFirst(2)).precomposedStringWithCanonicalMapping)
    }
    expected.place(at: place)
    #expect(try scene.document(id) == expected && scene.document(other) == untouched)
    #expect(try scene.path(of: id) == path.precomposedStringWithCanonicalMapping)
    #expect(try await scene.compare() == ComparisonReport())
}

/// Each one is in the place of the other one, or next to it.
@Test func followsDocumentsThatChangePlaces() async throws {
    let scene = try Scene(), library = scene.library
    let x = try await scene.add("x.pdf", "one"), y = try await scene.add("y.pdf", "two"), z = try await scene.add("z.pdf", "six")
    for (old, new) in [("x", "t"), ("y", "x"), ("z", "y"), ("t", "z")] { try library.moveByHand("A/\(old).pdf", to: "A/\(new).pdf") }
    #expect(try await scene.compare() == ComparisonReport(moved: [x, y, z]))
    #expect(try [x, y, z].map(scene.path) == ["A/z.pdf", "A/x.pdf", "A/y.pdf"])
    try library.expectConsistentIndex(scene.store, [x, y, z])
}

/// Edited and moved: the same file with another content.
@Test func followsAnEditedDocument() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try library.edit("A/x.pdf", atomically: false)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id], changed: [id]))
    try library.expectConsistentIndex(scene.store, [id])
}

/// Many apps save into a new file. After a comparison, the app knows its ID, so it can follow it.
@Test(arguments: [false, true]) func followsADocumentAfterItGotANewFile(isEdited: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    if isEdited { try library.edit("A/x.pdf", atomically: true) } else { try scene.renewID("A/x.pdf") }
    #expect(try await scene.compare() == ComparisonReport(changed: isEdited ? [id] : []))
    try library.expectConsistentIndex(scene.store, [id])
    #expect(try scene.document(id).state == .filed)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    try library.expectConsistentIndex(scene.store, [id])
}

/// A new ID and another place at once. Only the content is left.
@Test func recognizesADocumentByItsContent() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "1234")
    let other = try await scene.add("y.pdf", "5678")
    for path in ["A/x.pdf", "A/y.pdf"] { try scene.renewID(path) }
    try library.moveByHand("A/x.pdf", to: "B/new.pdf")
    try library.moveByHand("A/y.pdf", to: "A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id, other]))
    #expect(try scene.path(of: id) == "B/new.pdf" && scene.path(of: other) == "A/x.pdf")
    try library.expectConsistentIndex(scene.store, [id, other])
}

/// A document that is outside all folders gets into one by itself, if the user adds that to the list.
@Test func namesTheFolderThatTheUserAddedLater() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try library.addFolder("Other")
    try library.moveByHand("A/x.pdf", to: "Other/x.pdf")
    #expect(try await scene.compare().moved == [id])
    let folder = try await scene.folders.add(name: "Other", details: "", subfolderPerYear: false)
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id).location == .folder(folder.id, path: "x.pdf") && scene.document(id).folderID == folder.id)
}

// MARK: Missing

@Test(arguments: ["A/x.pdf", "B/y.pdf"]) func marksAMissingDocumentAndBringsItBack(path: String) async throws {
    let scene = try Scene(), id = try await scene.add("x.pdf"), before = try scene.document(id)
    try scene.takeOut("A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
    var expected = before
    expected.state = .missing
    #expect(try scene.document(id) == expected)
    #expect(try await scene.compare() == ComparisonReport())
    try scene.bringBack(to: path)
    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
    #expect(try scene.document(id).state == .filed && scene.path(of: id) == path)
    try scene.library.expectConsistentIndex(scene.store, [id])
}

/// Nobody would look for a document in the trash.
@Test func callsADocumentInTheTrashMissing() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try library.addFolder(".Trash")
    try library.moveByHand("A/x.pdf", to: ".Trash/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
    try library.moveByHand(".Trash/x.pdf", to: "B/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
}

/// The user is asked about it, but the file is gone.
@Test(arguments: [ReviewReason.fileReplaced, .moveFailed, .bothCopiesFound])
func aDocumentInReviewCanBeMissing(reason: ReviewReason) async throws {
    let scene = try Scene(), id = try await scene.add("x.pdf")
    var document = try scene.document(id)
    document.state = .review
    document.reasons = [reason]
    try scene.store.save(document)
    try scene.takeOut("A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
}

/// What the user still has to decide is not forgotten.
@Test func aDocumentInReviewReturnsToReview() async throws {
    let scene = try Scene(), id = try await scene.add("x.pdf")
    var document = try scene.document(id)
    document.state = .review
    document.reasons = [.foundAtOldPlace]
    try scene.store.save(document)
    try scene.takeOut("A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
    try scene.bringBack(to: "B/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
    #expect(try scene.document(id).state == .review && scene.document(id).reasons == [.foundAtOldPlace])
}

@Test(arguments: [false, true], ["library", "_Inbox"])
func changesNothingWithoutTheLibrary(isDuringTheSearch: Bool, vanishing: String) async throws {
    let library = try TestLibrary(inboxInside: false), scene = try Scene(library)
    let ids = [try await scene.add("x.pdf"), try await scene.add("y.pdf")]
    try library.moveByHand("A/x.pdf", to: "B/x.pdf")
    let before = try ids.map(scene.document), root = library.root.appending(path: vanishing), away = library.root.appending(path: "away")
    let files = TestFiles(beforeList: { url in
        if url.lastPathComponent == "B" || !isDuringTheSearch { try? FileManager.default.moveItem(at: root, to: away) }
    })
    await #expect(throws: FilingError.store(.notFound)) { try await Scene(library, files: files).librarian.compare() }
    #expect(try ids.map(scene.document) == before)
}

/// It is not in a place that can be read, and that is all that is known.
@Test(arguments: [false, true]) func marksNothingMissingAfterAnIncompleteSearch(isInICloud: Bool) async throws {
    let scene = try Scene(), library = scene.library, gone = try await scene.add("x.pdf"), moved = try await scene.add("y.pdf")
    try library.addFolder("Closed")
    try scene.takeOut("A/x.pdf")
    try library.moveByHand("A/y.pdf", to: "B/y.pdf")
    if isInICloud {
        try library.files.makePlaceholder(library.url.appending(path: "Closed"))
    } else {
        library.files.state.withLock { _ = $0.unreadable.insert("Closed") }
    }
    let before = try scene.document(gone)
    #expect(try await scene.compare() == ComparisonReport(moved: [moved], unchecked: [gone]))
    #expect(try scene.document(gone) == before)
    // Only the names in the folder were asked for.
    #expect(library.files.state.withLock { Set($0.downloads.map(\.lastPathComponent)) } == (isInICloud ? ["Closed"] : []))
    library.files.state.withLock { $0.unreadable = []; $0.placeholders = [] }
    #expect(try await scene.compare() == ComparisonReport(missing: [gone]))
}

/// The search does not need a hidden folder. Only this one document could be in there.
@Test func goesOnAfterAHiddenFolderThatCannotBeRead() async throws {
    let scene = try Scene(), library = scene.library
    try library.addFolder("A/.Closed")
    let hidden = try await scene.add(".Closed/x.pdf", "1"), ids = [try await scene.add("y.pdf", "22"), try await scene.add("z.pdf", "333")]
    try library.files.makePlaceholder(library.url.appending(path: "A/.Closed"))
    try library.moveByHand("A/y.pdf", to: "B/y.pdf")
    try scene.takeOut("A/z.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [ids[0]], missing: [ids[1]], unchecked: [hidden]))
    #expect(try scene.document(hidden).state == .filed)
}

/// The document moves from a folder that was not read yet into one that was.
@Test func looksTwiceBeforeItCallsADocumentMissing() async throws {
    let library = try TestLibrary(), scene = try Scene(library), id = try await scene.add("x.pdf")
    for name in ["X1", "X2"] { try library.addFolder(name) }
    try library.moveByHand("A/x.pdf", to: "X1/x.pdf")
    let listed = Mutex<Set<String>>([])
    let files = TestFiles(beforeList: { url in
        let name = url.lastPathComponent
        guard name.hasPrefix("X"), listed.withLock({ $0.count }) < 2 else { return }
        listed.withLock { _ = $0.insert(name) }
        try? library.moveByHand("\(name)/x.pdf", to: "\(name == "X1" ? "X2" : "X1")/x.pdf")
    })
    #expect(try await Scene(library, files: files).librarian.compare() == ComparisonReport(moved: [id]))
    try library.expectConsistentIndex(scene.store, [id])
}

// MARK: Whose file it is

/// The documents have the same size, so only the content tells them apart.
@Test func neverGivesADocumentTheFileOfAnotherOne() async throws {
    let scene = try Scene(), library = scene.library
    let gone = try await scene.add("x.pdf", "1111"), other = try await scene.add("y.pdf", "2222")
    try scene.takeOut("A/x.pdf")
    try library.moveByHand("A/y.pdf", to: "A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [other], missing: [gone]))
    try library.expectConsistentIndex(scene.store, [other])
}

/// A restored library has new IDs, and the old one of a document belongs to another one now.
@Test(arguments: [false, true]) func doesNotFollowAReusedID(isInICloud: Bool) async throws {
    let scene = try Scene(), library = scene.library, names = ["x", "y", "z"]
    var ids: [DocumentID] = []
    for name in names { ids.append(try await scene.add("\(name).pdf", "content of \(name)")) }
    let real = try names.map { try scene.entry("A/\($0).pdf").fileID }
    for (index, id) in ids.enumerated() {
        var document = try scene.document(id)
        document.fileID = index == 0 ? 4711 : real[index - 1]
        try scene.store.save(document)
    }
    let before = try ids.map(scene.document)
    if isInICloud { for name in names { try library.files.makePlaceholder(library.url.appending(path: "A/\(name).pdf")) } }
    let result = try await scene.compare()
    #expect(try ids.map(scene.path) == names.map { "A/\($0).pdf" } && ids.map(scene.document).allSatisfy { $0.state == .filed })
    if isInICloud {
        // All have the same size, and nobody can read them.
        #expect(result == ComparisonReport(unchecked: ids))
        #expect(try ids.map(scene.document) == before)
        library.files.state.withLock { $0.placeholders = [] }
        #expect(try await scene.compare() == ComparisonReport())
    } else {
        #expect(result == ComparisonReport())
    }
    try library.expectConsistentIndex(scene.store, ids)
}

/// The same scan was filed twice, and one of them is deleted.
@Test func keepsTwoDocumentsWithTheSameContentApart() async throws {
    let scene = try Scene(), first = try await scene.add("x.pdf", "same"), second = try await scene.add("y.pdf", "same")
    try scene.takeOut("A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [first]))
    #expect(try scene.path(of: second) == "A/y.pdf")
}

/// A document that is still in the inbox by the index, but was moved into the library by hand.
@Test func doesNotTakeTheFileOfADocumentInTheInbox() async throws {
    let scene = try Scene(), library = scene.library, filed = try await scene.add("x.pdf", "same")
    let waiting = try await library.addDocument(at: .inbox(name: "Scan.pdf"), content: "same"), before = try scene.document(waiting)
    try scene.takeOut("A/x.pdf")
    try library.moveByHand("_Inbox/Scan.pdf", to: "A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [filed]))
    #expect(try scene.document(waiting) == before)
}

/// The original is somewhere else, edited, and there is a new file in its old place.
@Test func asksNobodyAndChangesNothingIfTwoFilesCouldBeTheDocument() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), before = try scene.document(id)
    try library.edit("A/x.pdf", atomically: false)
    try library.moveByHand("A/x.pdf", to: "B/x.pdf")
    try library.addFile("A/x.pdf", "another")
    #expect(try await scene.compare() == ComparisonReport(unchecked: [id]))
    #expect(try scene.document(id) == before)
}

// MARK: Placeholders

/// The content is not on the Mac, and nobody asks for it. The ID is enough, or the place with the size.
@Test(arguments: [false, true]) func followsAPlaceholder(hasNewID: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), before = try scene.document(id)
    if hasNewID {
        try scene.renewID("A/x.pdf")
        try library.files.makePlaceholder(library.url.appending(path: "A/x.pdf"))
        #expect(try await scene.compare() == ComparisonReport())
        #expect(try scene.document(id).fileID == scene.entry("A/x.pdf").fileID && scene.document(id).sha256 == before.sha256)
    } else {
        try library.files.makePlaceholder(library.url.appending(path: "A/x.pdf"))
    }
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.path(of: id) == "B/y.pdf" && scene.document(id).sha256 == before.sha256)
    #expect(library.files.state.withLock { $0.downloads } == [])
}

/// It has the right size, but a new ID and another place. It could be the document.
@Test func doesNotCallADocumentMissingThatCouldBeAPlaceholder() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try scene.renewID("A/x.pdf")
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    try library.files.makePlaceholder(library.url.appending(path: "B/y.pdf"))
    #expect(try await scene.compare() == ComparisonReport(unchecked: [id]))
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
}

/// Another app keeps the only file that could be the document.
/// With the new checksum, the file can be recognized if it gets another ID later.
@Test func learnsTheContentOfAnEditedDocument() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try library.edit("A/x.pdf", atomically: false)
    #expect(try await scene.compare() == ComparisonReport(changed: [id]))
    #expect(try scene.document(id).size == scene.entry("A/x.pdf").size)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    try scene.renewID("B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.path(of: id) == "B/y.pdf")
}

/// Nobody finds a document by words that are not in it anymore. What the user knows about it stays.
@Test(arguments: ["in place", "new file", "moved", "only in iCloud"])
func forgetsTheTextOfAnEditedDocument(change: String) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), other = try await scene.add("other.pdf", "2")
    var document = try scene.document(id)
    document.metadata = DocumentMetadata(documentType: "T", sender: "Sender", date: nil, referenceYear: nil, title: "t", tags: [])
    try scene.store.save(document)
    for id in [id, other] { try scene.store.saveText([PageText(page: 1, text: "before", source: .ocr)], for: id) }

    try library.edit("A/x.pdf", atomically: change == "new file")
    if change == "moved" { try library.moveByHand("A/x.pdf", to: "B/y.pdf") }
    if change == "only in iCloud" { try library.files.makePlaceholder(library.url.appending(path: "A/x.pdf")) }
    #expect(try await scene.compare() == ComparisonReport(moved: change == "moved" ? [id] : [], changed: [id]))
    #expect(try scene.store.text(of: id).isEmpty && scene.document(id).metadata == document.metadata)
    #expect(try await scene.store.search("before", limit: 5).map(\.documentID) == [other])
    #expect(try await scene.store.search("sender", limit: 5).map(\.documentID) == [id])
    if change == "only in iCloud" { #expect(try scene.document(id).sha256 == nil) }
    #expect(try await scene.compare() == ComparisonReport())
}

/// The date of the change says that somebody has to look, and the content says whether it is another one.
@Test(arguments: [false, true], [false, true]) func noticesAnEditThatKeepsTheSize(isEdited: Bool, isInICloud: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "12345")
    try scene.store.saveText([PageText(page: 1, text: "before", source: .ocr)], for: id)
    let file = library.url.appending(path: "A/x.pdf"), before = try scene.document(id)
    try Data((isEdited ? "54321" : "12345").utf8).write(to: file)
    let entry = try scene.entry("A/x.pdf")
    #expect(entry.modified != before.modified && entry.size == before.size)
    if isInICloud {
        try library.files.makePlaceholder(file)
        // No content is asked for because of a date.
        for _ in 0..<2 { #expect(try await scene.compare() == ComparisonReport(unchecked: [id])) }
        #expect(try scene.document(id) == before && scene.store.text(of: id).count == 1)
        library.files.state.withLock { $0.placeholders = [] }
    }
    #expect(try await scene.compare() == ComparisonReport(changed: isEdited ? [id] : []))
    #expect(try scene.store.text(of: id).isEmpty == isEdited && scene.document(id).modified == entry.modified)
    #expect(try await scene.document(id).sha256 == library.files.sha256(of: file))
    library.files.state.withLock { _ = $0.held.insert("x.pdf") }
    #expect(try await scene.compare() == ComparisonReport())
}

/// Reading every new document again would take too long.
@Test func storesAnUnknownDateOfAChange() async throws {
    let scene = try Scene(), id = try await scene.add("x.pdf")
    var document = try scene.document(id)
    let date = document.modified
    document.modified = nil
    try scene.store.save(document)
    scene.library.files.state.withLock { _ = $0.held.insert("x.pdf") }
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id).modified == date && date != nil)
}

/// The place has changed, and nobody has looked at the content.
@Test func aMovedPlaceholderKeepsItsDate() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "12345"), before = try scene.document(id)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    let file = library.url.appending(path: "B/y.pdf")
    try Data("54321".utf8).write(to: file)
    try library.files.makePlaceholder(file)
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.document(id).modified == before.modified)
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await scene.compare() == ComparisonReport(changed: [id]))
}

/// The move notices the edit before a comparison does, and learns the new checksum.
@Test(arguments: [false, true]) func aMoveForgetsTheTextOfAnEditedDocument(isEdited: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try scene.store.saveText([PageText(page: 1, text: "before", source: .ocr)], for: id)
    if isEdited { try library.edit("A/x.pdf", atomically: false) }
    _ = try await scene.services.filer.move(id, to: library.b.id, subfolder: nil, name: "y.pdf", kind: .correction, trigger: .user)
    #expect(try scene.store.text(of: id).isEmpty == isEdited)
    #expect(try await scene.store.search("before", limit: 5).isEmpty == isEdited)
    #expect(try await scene.compare() == ComparisonReport())
}

/// The same content in a new file has the same text.
@Test func keepsTheTextOfAnUnchangedDocument() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try scene.store.saveText([PageText(page: 1, text: "text", source: .ocr)], for: id)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    try scene.renewID("B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.store.text(of: id).count == 1)
}

/// Something else has its place, and nobody knows that file either.
@Test func aThrownAwayDocumentClaimsNothing() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), other = try await scene.add("y.pdf")
    try library.addFolder(".Trash")
    try library.moveByHand("A/x.pdf", to: ".Trash/x.pdf")
    try library.edit("A/y.pdf", atomically: false)
    try library.moveByHand("A/y.pdf", to: "A/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(moved: [other], changed: [other], missing: [id]))
}

/// The user put it back into the inbox. The copy in the library is not the document.
@Test func prefersTheFileInTheInboxToACopy() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "same")
    try library.moveByHand("A/x.pdf", to: "_Inbox/x.pdf")
    try library.addFile("B/copy.pdf", "same")
    let before = try scene.document(id)
    #expect(try await scene.compare() == ComparisonReport(inInbox: [id]))
    #expect(try scene.document(id) == before)
}

/// Otherwise the index would have two documents with one content, and none for the moved file.
@Test func doesNotTakeACopyOfAnotherDocumentForAnEditedOne() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), other = try await scene.add("y.pdf", "other")
    try library.moveByHand("A/x.pdf", to: "B/z.pdf")
    try scene.renewID("B/z.pdf")
    try library.addFile("A/x.pdf", "other")
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.path(of: id) == "B/z.pdf" && scene.path(of: other) == "A/y.pdf")
}

@Test func waitsForAFileThatCannotBeRead() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try scene.renewID("A/x.pdf")
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    library.files.state.withLock { _ = $0.held.insert("y.pdf") }
    #expect(try await scene.compare() == ComparisonReport(unchecked: [id]))
}

// MARK: Inbox

@Test func doesNotCompareTheInbox() async throws {
    let scene = try Scene(), library = scene.library, id = try await library.addDocument(), before = try scene.document(id)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "_Inbox/Scan 2.pdf")
    #expect(try await scene.compare() == ComparisonReport())
    try scene.takeOut("_Inbox/Scan 2.pdf")
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id) == before)
}

/// Whoever scans the inbox takes care of it. It is not missing.
@Test(arguments: [false, true]) func reportsAFiledDocumentThatIsInTheInbox(wasMissing: Bool) async throws {
    let scene = try Scene(), id = try await scene.add("x.pdf")
    try scene.takeOut("A/x.pdf")
    if wasMissing { #expect(try await scene.compare() == ComparisonReport(missing: [id])) }
    let before = try scene.document(id)
    try scene.bringBack(to: "_Inbox/x.pdf")
    #expect(try await scene.compare() == ComparisonReport(inInbox: [id]))
    #expect(try scene.document(id) == before)
}

/// The scanner of the inbox never looks there, and a place for it does not exist in the index.
@Test(arguments: [false, true], [false, true])
func aDocumentBelowTheInboxIsMissing(isInboxInLibrary: Bool, hasOtherFileInPlace: Bool) async throws {
    let scene = try Scene(TestLibrary(inboxInside: isInboxInLibrary)), library = scene.library
    for folder in [library.a, library.b] { try scene.learnID(of: folder) }
    let id = try await scene.add("x.pdf"), folder = library.inbox.appending(path: "Sub")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.moveItem(at: library.url.appending(path: "A/x.pdf"), to: folder.appending(path: "x.pdf"))
    if hasOtherFileInPlace { try library.addFile("A/x.pdf", "something else") }
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
    #expect(try await scene.compare() == ComparisonReport())
    try FileManager.default.moveItem(at: folder.appending(path: "x.pdf"), to: library.url.appending(path: "B/x.pdf"))
    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
}

// MARK: After a crash

/// `Recovery` could not say if the file at the target is the document. With the same content, it is.
@Test(arguments: [false, true]) func settlesAReplacedFile(isSame: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await library.addDocument(content: "1234")
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    let file = library.url.appending(path: "A/Name.pdf")
    try Data((isSame ? "1234" : "5678").utf8).write(to: file, options: .atomic)
    try library.files.makePlaceholder(file)
    #expect(try await scene.services.recovery.run() == [.fileReplaced(entry.id)])
    let before = try scene.document(id)
    library.files.state.withLock { $0.downloads = [] }
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id) == before)

    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await scene.compare() == ComparisonReport())
    if isSame {
        #expect(try scene.document(id).state == .filed && scene.document(id).reasons == [] && scene.document(id).filedAt != nil)
        try library.expectConsistentIndex(scene.store, [id])
    } else {
        #expect(try scene.document(id) == before)
    }
}

/// The same after an undo that returned it to the inbox. It is never filed automatically again.
@Test func settlesAReplacedFileInTheInbox() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "1234")
    let entry = try library.plan(id, to: .inbox(name: "Scan.pdf"), kind: .undo)
    try library.moveByHand("A/x.pdf", to: "_Inbox/Scan.pdf")
    try scene.renewID("_Inbox/Scan.pdf")
    let file = library.url.appending(path: "_Inbox/Scan.pdf")
    try library.files.makePlaceholder(file)
    #expect(try await scene.services.recovery.run() == [.fileReplaced(entry.id)])
    library.files.state.withLock { $0.placeholders = []; $0.downloads = [] }
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id).state == .review && scene.document(id).reasons == [.returnedByUndo])
    try library.expectConsistentIndex(scene.store, [id])
}

/// Another app saved the document at the target, and there is a new scan at the old place. So
/// `Recovery` had to call it missing.
@Test(arguments: [false, true]) func findsADocumentThatRecoveryCalledMissing(isSame: Bool) async throws {
    let scene = try Scene(), library = scene.library, id = try await library.addDocument(content: "1234")
    let entry = try library.plan(id, to: .folder(library.a.id, path: "Name.pdf"))
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Name.pdf")
    try library.edit("A/Name.pdf", atomically: true)
    try library.addFile("_Inbox/Scan 1.pdf", "a new scan")
    guard case .neitherFound = try await scene.services.recovery.run().first else { Issue.record(); return }
    #expect(try scene.document(id).state == .missing)
    if isSame { try Data("1234".utf8).write(to: library.url.appending(path: "A/Name.pdf"), options: .atomic) }

    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
    let document = try scene.document(id)
    #expect(document.location == entry.target && document.folderID == library.a.id)
    if isSame {
        #expect(document.state == .filed && document.reasons == [])
        try library.expectConsistentIndex(scene.store, [id])
    } else {
        // Only the user can say that this is the document.
        #expect(document.state == .review && document.reasons.contains(.fileReplaced) && document.fileID == entry.fileID)
    }
    #expect(try await scene.compare() == ComparisonReport())
}

/// After a power failure, the file was neither where the index says nor at its old place.
@Test func findsADocumentAfterALostMove() async throws {
    let scene = try Scene(), library = scene.library, id = try await library.addDocument()
    _ = try await scene.services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    let after = try Scene(library, store: try library.restartedStore())
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    // Recovery looks first.
    #expect(try await after.librarian.compare() == ComparisonReport())
    #expect(try await after.services.recovery.run() == [])
    #expect(try await after.librarian.compare() == ComparisonReport(moved: [id]))
    try library.expectConsistentIndex(scene.store, [id])
}

@Test func leavesADocumentWithAnInterruptedMoveAlone() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    let entry = try library.plan(id, to: .folder(library.b.id, path: "y.pdf"), kind: .correction), before = try scene.document(id)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id) == before)
    #expect(try await scene.services.recovery.run() == [.completed(entry.id)])
}

/// `Recovery` will find the file. Nobody else gets it, even with the same content.
@Test func leavesTheFileOfAMissingDocumentWithAnInterruptedMoveAlone() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf", "same"), other = try await scene.add("y.pdf", "same")
    _ = try library.plan(id, to: .folder(library.b.id, path: "y.pdf"), kind: .correction)
    var document = try scene.document(id)
    document.state = .missing
    try scene.store.save(document)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    try scene.takeOut("A/y.pdf")
    #expect(try await scene.compare() == ComparisonReport(missing: [other]))
    #expect(try scene.document(id) == document)
}

// MARK: Folders that are not settled

/// The user has renamed the folder and made a new one. Until they say which is right, its documents
/// stay as they are, wherever they really are.
@Test(arguments: [false, true]) func keepsDocumentsInAnUnconfirmedFolder(isRenamedOneRight: Bool) async throws {
    let scene = try Scene(), library = scene.library
    let ids = [try await scene.add("x.pdf"), try await scene.add("y.pdf"), try await scene.add("z.pdf")]
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    try scene.takeOut("C/z.pdf")
    #expect(try await scene.folders.refresh() == FolderCheck(missing: [], unchecked: [library.a.id]))
    let before = try ids.map(scene.document)
    #expect(try await scene.compare() == ComparisonReport(unchecked: [ids[2]]))
    #expect(try ids.map(scene.document) == before)

    _ = try await scene.folders.relocate(library.a.id, to: library.url.appending(path: isRenamedOneRight ? "C" : "A"))
    #expect(try await scene.compare() == ComparisonReport(moved: isRenamedOneRight ? [] : Array(ids.prefix(2)), missing: [ids[2]]))
    #expect(try ids.prefix(2).map(scene.path) == ["C/x.pdf", "C/y.pdf"])
}

/// The app has lost the folder, because another one has its place. It looks for the documents all the same.
@Test func looksForTheDocumentsOfADisplacedFolder() async throws {
    let scene = try Scene(), library = scene.library
    let ids = [try await scene.add("x.pdf"), try await scene.add("y.pdf")], inB = try await scene.add("x.pdf", in: library.b)
    try library.moveByHand("A/x.pdf", to: "B/other.pdf")
    try FileManager.default.moveItem(at: library.url.appending(path: "A"), to: library.root.appending(path: "A"))
    try library.moveByHand("B", to: "A")
    #expect(try await scene.folders.refresh() == FolderCheck(missing: [library.a.id], unchecked: []))
    let before = try scene.document(ids[1])
    #expect(try await scene.compare() == ComparisonReport(moved: [ids[0]], unchecked: [ids[1]]))
    #expect(try scene.document(ids[1]) == before && scene.path(of: ids[0]) == "A/other.pdf" && scene.path(of: inB) == "A/x.pdf")

    // It is back. The user has not located it yet, but everything in it is where it belongs.
    try FileManager.default.moveItem(at: library.root.appending(path: "A"), to: library.url.appending(path: "C"))
    #expect(try await scene.compare() == ComparisonReport())
    _ = try await scene.folders.relocate(library.a.id, to: library.url.appending(path: "C"))
    #expect(try await scene.compare() == ComparisonReport())
    try library.expectConsistentIndex(scene.store, ids + [inB])
}

/// The folder is gone with everything in it.
@Test func marksTheDocumentsOfADeletedFolderAsMissing() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try FileManager.default.moveItem(at: library.url.appending(path: "A"), to: library.root.appending(path: "A"))
    #expect(try await scene.folders.refresh() == FolderCheck(missing: [library.a.id], unchecked: []))
    #expect(try await scene.compare() == ComparisonReport(missing: [id]))
    try FileManager.default.moveItem(at: library.root.appending(path: "A"), to: library.url.appending(path: "A"))
    #expect(try await scene.compare() == ComparisonReport(returned: [id]))
}

/// `refresh` has not run yet, so the index has the old name of the folder.
@Test func doesNotTakeDocumentsOutOfARenamedFolder() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf"), before = try scene.document(id)
    try library.moveByHand("A", to: "C")
    #expect(try await scene.compare() == ComparisonReport())
    #expect(try scene.document(id) == before)
}

/// The app does not ask about a folder that the user took out of the list, so its documents are followed.
@Test func followsTheDocumentsOfARemovedFolder() async throws {
    let scene = try Scene(), library = scene.library, id = try await scene.add("x.pdf")
    try await scene.folders.deactivate(library.a.id)
    try library.moveByHand("A", to: "C")
    #expect(try await scene.folders.refresh() == FolderCheck(missing: [], unchecked: []))
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
    #expect(try scene.path(of: id) == "C/x.pdf")
}

// MARK: At the same time

/// A move is not held up by the search, and the search does not take it back.
///
/// It blocks a thread and needs another one, which can take a while if all tests run.
@Test(.timeLimit(.minutes(5))) func aMoveDoesNotWaitForTheSearch() async throws {
    let library = try TestLibrary(), scene = try Scene(library), ids = [try await scene.add("x.pdf"), try await scene.add("y.pdf")]
    try library.moveByHand("A/y.pdf", to: "B/y.pdf")
    let filer = scene.services.filer, isFirst = Mutex(true)
    let files = TestFiles(beforeList: { url in
        guard url.lastPathComponent == "B", isFirst.withLock({ let first = $0; $0 = false; return first }) else { return }
        // The search stands still until the move is done.
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            _ = try? await filer.move(ids[0], to: library.b.id, subfolder: nil, name: "z.pdf", kind: .correction, trigger: .user)
            done.signal()
        }
        done.wait()
    })
    let librarian = Librarian(files: files, store: scene.store, roots: library.roots, filer: filer, recognizer: NoReader(), clock: library.tick)
    let result = try await librarian.compare()
    #expect(result.moved == [ids[1]] && result.missing == [])
    #expect(try scene.path(of: ids[0]) == "B/z.pdf" && scene.document(ids[0]).state == .filed)
    try library.expectConsistentIndex(scene.store, ids)
}

/// The user moves the file again after the search.
@Test func checksAgainBeforeItChangesTheIndex() async throws {
    let library = try TestLibrary(), scene = try Scene(library), id = try await scene.add("x.pdf"), before = try scene.document(id)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    let looks = Mutex(0)
    // Nothing else looks at the file itself: first before its content is compared.
    let files = HookedFiles(library.files, after: { call in
        guard call.name == .sha256, looks.withLock({ $0 += 1; return $0 }) == 1 else { return }
        try library.moveByHand("B/y.pdf", to: "B/z.pdf")
    })
    #expect(try await Scene(library, files: files).librarian.compare() == ComparisonReport(unchecked: [id]))
    #expect(try scene.document(id) == before)
    #expect(try await scene.compare() == ComparisonReport(moved: [id]))
}

@Test func stopsWhenItIsCancelled() async throws {
    let library = try TestLibrary(), scene = try Scene(library), id = try await scene.add("x.pdf"), before = try scene.document(id)
    for number in 1...20 { try library.addFolder("Folder \(number)") }
    try scene.takeOut("A/x.pdf")
    let count = Mutex(0)
    let files = TestFiles(beforeList: { url in
        guard url.lastPathComponent.hasPrefix("Folder") else { return }
        count.withLock { $0 += 1 }
        withUnsafeCurrentTask { $0?.cancel() }
    })
    let librarian = try Scene(library, files: files).librarian
    await #expect(throws: CancellationError.self) { try await Task { try await librarian.compare() }.value }
    #expect(count.withLock { $0 } == 1)
    #expect(try scene.document(id) == before)
}

/// One document that cannot be saved stops everything, but what was saved before is right.
@Test func canBeInterruptedAnywhere() async throws {
    let library = try TestLibrary(), scene = try Scene(library)
    let ids = [try await scene.add("x.pdf"), try await scene.add("y.pdf"), try await scene.add("z.pdf")]
    try library.moveByHand("A/x.pdf", to: "B/x.pdf")
    try library.moveByHand("A/y.pdf", to: "B/y.pdf")
    try scene.takeOut("A/z.pdf")
    var calls = 0
    while true {
        let power = Power(calls: calls)
        _ = try? await Scene(library, store: PoweredStore(base: scene.store, power: power)).librarian.compare()
        for id in ids.prefix(2) where try scene.path(of: id).hasPrefix("B/") {
            #expect(try scene.entry(scene.path(of: id)).fileID == scene.document(id).fileID)
        }
        if power.isOn { break }
        calls += 1
    }
    #expect(calls > 3)
    #expect(try ids.map { try scene.document($0).state } == [.filed, .filed, .missing])
    try library.expectConsistentIndex(scene.store, Array(ids.prefix(2)))
}
