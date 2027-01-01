import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

// Two files have new IDs, from iCloud or a backup, and the user has exchanged their names in Finder. Then the
// index has the file of another document at the place of each one, and no ID says so.

extension ReviewDesk {
    /// Two filed documents with their texts.
    fileprivate func two() async throws -> [DocumentID] {
        var ids: [DocumentID] = []
        for (name, folder) in [("x.pdf", library.a), ("y.pdf", library.b)] {
            let id = try await library.addDocument(content: letter(ids.count + 1))
            try change(id) { $0.metadata = letterMetadata() }
            try store.saveText([PageText(page: 1, text: letter(ids.count + 1), source: .ocr)], for: id)
            _ = try await parts.filer.move(id, to: folder.id, subfolder: nil, name: name, kind: .filing, trigger: .user)
            ids.append(id)
        }
        return ids
    }

    fileprivate func renew(_ path: String) throws {
        let file = library.url.appending(path: path)
        try Data(contentsOf: file).write(to: file, options: .atomic)
    }

    fileprivate func exchange(_ one: String, _ other: String) throws {
        for path in [one, other] { try renew(path) }
        for (old, new) in [(one, "T"), (other, one), ("T", other)] { try library.moveByHand(old, to: new) }
    }

    /// Every document has its own content again, and the text of it.
    fileprivate func expectOwnFiles(_ ids: [DocumentID], _ contents: [DocumentID: String?]) throws {
        try library.expectConsistentIndex(store, ids)
        for id in ids {
            #expect(try document(id).sha256 == contents[id])
            #expect(try store.text(of: id).map(\.text) == [letter(ids.firstIndex(of: id)! + 1)])
        }
    }
}

enum Attempt: CaseIterable, Sendable { case move, correct, confirm, changeTheType, undo }

@Test(arguments: Attempt.allCases) func neverTakesTheFileOfAnotherDocument(attempt: Attempt) async throws {
    let desk = try ReviewDesk(), ids = try await desk.two(), id = ids[0]
    let contents = try Dictionary(uniqueKeysWithValues: ids.map { ($0, try desk.document($0).sha256) })
    try desk.exchange("A/x.pdf", "B/y.pdf")
    let before = try ids.map { try desk.document($0) }
    func work() async throws {
        switch attempt {
        case .move:
            _ = try await desk.parts.filer
                .move(id, to: desk.library.b.id, subfolder: nil, name: "z.pdf", kind: .correction, trigger: .user)
        case .correct: try await desk.correct(id, in: desk.library.b)
        case .confirm: try await desk.confirm(id, in: desk.library.b)
        case .changeTheType: try await desk.correct(id, letterMetadata(type: "Brief"))
        case .undo: _ = try await desk.undoNewest(id)
        }
    }
    try await desk.expectNoMove(FilingError.fileOfAnotherDocument, work)
    #expect(try ids.map { try desk.document($0) } == before)

    let report = try await desk.librarian.compare()
    #expect(Set(report.moved) == Set(ids) && report.changed.isEmpty && report.missing.isEmpty && report.unchecked.isEmpty)
    try desk.expectOwnFiles(ids, contents)
    try await work()
    try desk.expectOwnFiles(ids, contents)
}

/// A missing document is looked for first, and that must not save the ID of the other file.
@Test func aMissingDocumentNeverTakesTheFileOfAnother() async throws {
    let desk = try ReviewDesk(), ids = try await desk.two()
    let contents = try Dictionary(uniqueKeysWithValues: ids.map { ($0, try desk.document($0).sha256) })
    try desk.change(ids[0]) { $0.state = .missing }
    try desk.exchange("A/x.pdf", "B/y.pdf")
    let before = try desk.document(ids[0])
    try await desk.expectNoMove(FilingError.fileOfAnotherDocument) { try await desk.correct(ids[0], in: desk.library.b) }
    desk.library.files.state.withLock { _ = $0.held.insert("x.pdf") }
    try await desk.expectNoMove(FilingError.store(.notLocal)) { try await desk.correct(ids[0], in: desk.library.b) }
    desk.library.files.state.withLock { $0.held = [] }
    #expect(try desk.document(ids[0]) == before)
    _ = try await desk.librarian.compare()
    try desk.expectOwnFiles(ids, contents)
}

/// The same paper is there twice. Nobody can tell the files apart, and it does not matter.
@Test func movesARealDuplicateWithANewID() async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: "same", state: .filed)
    let other = try await library.addDocument(at: .folder(library.b.id, path: "y.pdf"), content: "same", state: .filed)
    try desk.exchange("A/x.pdf", "B/y.pdf")
    _ = try await desk.parts.filer.move(id, to: library.b.id, subfolder: nil, name: "z.pdf", kind: .correction, trigger: .user)
    _ = try await desk.librarian.compare()
    try library.expectConsistentIndex(desk.store, [id, other])
}

/// A correction was interrupted after its move, and then the files were exchanged. `Recovery` only asks.
@Test func aReplacedFileIsNeverTheOneOfAnotherDocument() async throws {
    let desk = try ReviewDesk(), library = desk.library, ids = try await desk.two()
    let contents = try Dictionary(uniqueKeysWithValues: ids.map { ($0, try desk.document($0).sha256) })
    _ = try library.plan(ids[0], to: .folder(library.a.id, path: "new.pdf"), kind: .correction)
    try library.moveByHand("A/x.pdf", to: "A/new.pdf")
    try desk.exchange("A/new.pdf", "B/y.pdf")
    _ = try await library.services().recovery.run()
    #expect(try desk.document(ids[0]).reasons == [.fileReplaced] && desk.document(ids[0]).fileID != 0)
    try await desk.expectNoMove(FilingError.fileOfAnotherDocument) { try await desk.confirm(ids[0], in: library.b) }
    _ = try await desk.librarian.compare()
    try desk.expectOwnFiles(ids, contents)
    #expect(try ids.allSatisfy { try desk.document($0).state == .filed })
}

/// In the inbox, the next scan does what the comparison does in the library. The decisions of the user stay
/// with the content that they were about.
@Test(arguments: [false, true]) func exchangedFilesInTheInboxKeepTheirDocuments(isConfirmedFirst: Bool) async throws {
    let library = try TestLibrary(), model = ModelStub()
    // Without permission to file alone, nothing leaves the inbox.
    let scene = library.scene(model: model, alone: { false })
    for number in 1...2 { try library.addFile("_Inbox/Scan \(number).pdf", letter(number)) }
    try await scene.start()
    try await scene.advance(by: 5)
    let desk = ReviewDesk(library), first = try scene.document("Scan 1.pdf"), second = try scene.document("Scan 2.pdf")
    try await desk.review.leaveInInbox(first.id)
    try desk.exchange("_Inbox/Scan 1.pdf", "_Inbox/Scan 2.pdf")
    if isConfirmedFirst {
        try await desk.expectNoMove(FilingError.contentChanged) { try await desk.confirm(first.id) }
    }
    for _ in 1...2 { try await scene.look() }
    for (old, name) in [(first, "Scan 2.pdf"), (second, "Scan 1.pdf")] {
        let new = try desk.document(old.id)
        #expect(new.location == .inbox(name: name) && new.sha256 == old.sha256)
        #expect(try library.store.text(of: old.id).map(\.text) == [letter(old.id == first.id ? 1 : 2)])
    }
    #expect(try desk.document(second.id).state == .review && desk.document(second.id).reasons == second.reasons)
    if !isConfirmedFirst { #expect(try desk.document(first.id).state == .leftInInbox && model.requests.count == 2) }
    try library.expectConsistentIndex(library.store, [first.id, second.id])
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).count == 2)
}
