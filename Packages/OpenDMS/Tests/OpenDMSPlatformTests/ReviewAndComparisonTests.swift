import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

enum ReviewEntry: CaseIterable, Sendable { case moveFailed, foundAtOldPlace, fileReplaced }

/// Nobody else looks for documents in review that are in the library.
@Test(arguments: ReviewEntry.allCases) func aReviewEntryWithoutAFileIsSettledByTheComparison(entry: ReviewEntry) async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), state: .filed)
    let reason: ReviewReason = switch entry {
    case .moveFailed: .moveFailed
    case .foundAtOldPlace: .foundAtOldPlace
    case .fileReplaced: .fileReplaced
    }
    try desk.change(id) { ($0.state, $0.reasons) = (.review, [reason]) }
    #expect(try await desk.librarian.compare().missing.isEmpty)
    try FileManager.default.removeItem(at: library.url.appending(path: "A/x.pdf"))
    #expect(try await desk.librarian.compare() == ComparisonReport(missing: [id]))
    #expect(try desk.document(id).state == .missing)
    try await desk.expectNoMove(FilingError.sourceMissing) { try await desk.confirm(id) }
}

/// Without a text, no search would ever find it.
@Test func readsTheTextOfADocumentThatWasConfirmedFirst() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.change(id) { ($0.state, $0.reasons) = (.pending, []) }
    let filed = try await desk.confirm(id)
    #expect(try desk.store.text(of: id).isEmpty)
    #expect(try await desk.librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 1, unread: 0, last: id))
    #expect(try desk.store.text(of: id).map(\.text) == [letter()])
    #expect(filed.modified == (try file(desk, filed)).modified)
}

private func file(_ desk: ReviewDesk, _ document: Document) throws -> FileEntry {
    let url = try #require(desk.library.roots.url(for: document.location, folders: try desk.store.folders()))
    return try #require(try desk.library.files.entry(at: url))
}

/// The correction learns the new checksum, so the comparison would not see the edit anymore.
@Test func aCorrectionWithoutAMoveForgetsTheOldText() async throws {
    let desk = try ReviewDesk(), id = try await desk.scan()
    try desk.store.saveText([PageText(page: 1, text: "before", source: .ocr)], for: id)
    try await desk.confirm(id)
    try desk.library.edit("A/\(letterName)", atomically: false)
    let corrected = try await desk.correct(id, letterMetadata(type: "Brief"))
    #expect(try desk.store.text(of: id).isEmpty && corrected.modified == file(desk, corrected).modified)
}

/// The engine files a document with the date that belongs to its checksum. So the first comparison notices
/// an edit that keeps the size.
@Test func noticesAnEditRightAfterTheFiling() async throws {
    let library = try TestLibrary()
    try await library.confirmLetters(2)
    let scene = library.scene()
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    let filed = try scene.document("Scan 1.pdf"), desk = ReviewDesk(library)
    #expect(filed.state == .filed && filed.modified != nil)
    try Data(letter(7).utf8).write(to: library.url.appending(path: "A/\(letterName)"))
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [filed.id]))
    #expect(try desk.store.text(of: filed.id).isEmpty)
}

/// The last moment before the move is too late for the engine to ask again. But the text has to be the one of
/// the file.
@Test(arguments: [false, true]) func neverKeepsTheTextOfAFileSavedDuringTheFiling(isAfterTheMove: Bool) async throws {
    let library = try TestLibrary(), desk = ReviewDesk(library), isOn = Mutex(false)
    @Sendable func save(_ file: URL) throws {
        if isOn.withLock({ let old = $0; $0 = false; return old }) { try Data(letter(7).utf8).write(to: file) }
    }
    let files = TestFiles(
        beforeMove: { source, _ in if !isAfterTheMove { try save(source) } },
        afterMove: { _, target in if isAfterTheMove { try save(target) } })
    try await library.confirmLetters(2)
    let scene = library.scene(files: files)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    isOn.withLock { $0 = true }
    try await scene.start()
    for _ in 1...3 { try await scene.look() }
    let filed = try scene.document("Scan 1.pdf")
    #expect(!isOn.withLock { $0 } && filed.state == .filed)
    #expect(try desk.store.text(of: filed.id).isEmpty)
    try library.expectConsistentIndex(desk.store, [filed.id])
    _ = try await desk.librarian.readTexts(after: nil, atMost: 99)
    #expect(try desk.store.text(of: filed.id).map(\.text) == [letter(7)])
}

/// The comparison and the review have to agree on where nobody looks for a document.
@Test(arguments: [true, false]) func aFileInsideTheInboxIsGoneForEverybody(isInboxInside: Bool) async throws {
    let library = try TestLibrary(inboxInside: isInboxInside), desk = ReviewDesk(library), finder = FileFinder(
        files: library.files, store: library.store, roots: library.roots)
    let deep = library.inbox.appending(path: "Deep")
    try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: false)
    for path in ["x.pdf", "y.pdf"] {
        let id = try await library.addDocument(at: .folder(library.a.id, path: path), state: .filed)
        let old = library.url.appending(path: "A/\(path)")
        let new = deep.appending(path: old.lastPathComponent)
        try FileManager.default.moveItem(at: old, to: new)
        #expect(finder.isHidden(try #require(try library.files.entry(at: new))))
        if path == "x.pdf" {
            await #expect(throws: FilingError.sourceMissing) { try await desk.correct(id, in: library.b) }
        } else {
            #expect(try await desk.librarian.compare() == ComparisonReport(missing: [id]))
        }
        #expect(try desk.document(id).state == .missing)
    }
}
