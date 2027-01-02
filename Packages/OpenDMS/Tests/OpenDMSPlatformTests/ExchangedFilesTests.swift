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

    func renew(_ path: String) throws {
        let file = library.url.appending(path: path)
        try Data(contentsOf: file).write(to: file, options: .atomic)
    }

    func exchange(_ one: String, _ other: String) throws {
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

/// The engine has found out where the files of the inbox are, and then it has compared the library.
private func scan(_ library: TestLibrary) async throws {
    let scene = library.scene(alone: { false })
    try await scene.start()
    for _ in 1...2 { try await scene.look() }
    await scene.engine.stop()
}

enum Before: CaseIterable, Sendable { case nothing, correction, scan, unsettledMove }

/// One document waits in the inbox, or its last move has to be checked first. The comparison does not look for
/// its file, but must not give it to another document either.
@Test(arguments: Before.allCases) func neverTakesTheFileOfADocumentThatIsNotCompared(before: Before) async throws {
    let desk = try ReviewDesk(), library = desk.library, ids = try await desk.two(), one = ids[0], other = ids[1]
    let contents = try Dictionary(uniqueKeysWithValues: ids.map { ($0, try desk.document($0).sha256) })
    var store = library.store
    if before == .unsettledMove {
        store = try library.restartedStore()
        try store.save(try desk.document(one))
        try store.finishCheck(
            of: try store.entriesToCheck().filter { $0.documentID == one }.map(\.id), notMoved: [], document: nil, folders: [])
    } else {
        // The user files it again in Finder, and the app has not seen that yet.
        _ = try await desk.undoNewest(other)
        let scan = try #require(library.roots.url(for: try desk.document(other).location, folders: []))
        try FileManager.default.moveItem(at: scan, to: library.url.appending(path: "B/y.pdf"))
    }
    try desk.exchange("A/x.pdf", "B/y.pdf")
    switch before {
    case .nothing, .unsettledMove: break
    case .correction: try await desk.expectNoMove(FilingError.fileOfAnotherDocument) { try await desk.correct(one, in: library.b) }
    case .scan: try await scan(library)
    }
    let librarian = ReviewDesk(library, store: store).librarian
    #expect(try await librarian.compare().moved == (before == .scan ? [] : [one]))
    #expect(try desk.document(one).sha256 == contents[one])
    // Then the other one is looked for as well.
    if before == .unsettledMove { _ = try await library.services(store: store).recovery.run() } else { try await scan(library) }
    _ = try await librarian.compare()
    try desk.expectOwnFiles(ids, contents)
}

/// Its own file is gone, and the one in its place is from the inbox.
@Test func waitsIfTheFileCanBeFromTheInbox() async throws {
    let desk = try ReviewDesk(), library = desk.library
    let gone = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let waiting = try await desk.scan("Scan 2.pdf", 2), before = try desk.document(gone)
    try FileManager.default.removeItem(at: library.url.appending(path: "A/x.pdf"))
    try library.moveByHand("_Inbox/Scan 2.pdf", to: "A/x.pdf")
    try desk.renew("A/x.pdf")
    #expect(try await desk.librarian.compare() == ComparisonReport(unchecked: [gone]))
    #expect(try desk.document(gone) == before)
    try await scan(library)
    #expect(try desk.document(gone).state == .missing && desk.document(waiting).state == .filed)
    #expect(try await desk.librarian.compare() == ComparisonReport())
    try library.expectConsistentIndex(desk.store, [waiting])
}

/// Here the file in the inbox is still there. So the user has saved its content under the name of the other one.
@Test func takesACopyOfAFileInTheInbox() async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let waiting = try await desk.scan("Scan 2.pdf", 2)
    try Data(letter(2).utf8).write(to: library.url.appending(path: "A/x.pdf"), options: .atomic)
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [id]))
    try library.expectConsistentIndex(desk.store, [id, waiting])
}

/// The index was built again, and nobody has read the file since. Unknown is not different.
@Test(arguments: [false, true]) func takesADuplicateWithoutAChecksum(isOtherNew: Bool) async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: "same", state: .filed)
    let other = try await library.addDocument(at: .folder(library.b.id, path: "y.pdf"), content: "same", state: .filed)
    try desk.change(id) { ($0.sha256, $0.modified) = (nil, nil) }
    try desk.renew("A/x.pdf")
    if isOtherNew { try desk.renew("B/y.pdf") }
    #expect(try await desk.librarian.compare().unchecked.isEmpty)
    try library.expectConsistentIndex(desk.store, [id, other])
    #expect(try await desk.correct(id, in: library.b).state == .filed)
}

/// Also if the user gives the file a new name, or if it was away for a while.
@Test(arguments: [false, true], [false, true]) func aRenamedScanWithANewIDIsTheSame(isLeft: Bool, wasAway: Bool) async throws {
    let library = try TestLibrary(), model = ModelStub(), scene = library.scene(model: model, alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    let desk = ReviewDesk(library)
    if isLeft { try await desk.review.leaveInInbox(try scene.document("Scan 1.pdf").id) }
    let before = try scene.document("Scan 1.pdf")
    try desk.renew("_Inbox/Scan 1.pdf")
    let kept = library.root.appending(path: "kept.pdf")
    try FileManager.default.moveItem(at: library.inbox.appending(path: "Scan 1.pdf"), to: kept)
    if wasAway {
        for _ in 1...2 { try await scene.look() }
        #expect(try desk.document(before.id).state == .missing)
    }
    try FileManager.default.moveItem(at: kept, to: library.inbox.appending(path: "Other.pdf"))
    for _ in 1...3 { try await scene.look() }
    let after = try scene.document("Scan 1.pdf")
    #expect(after.id == before.id && after.location == .inbox(name: "Other.pdf") && after.sha256 == before.sha256)
    #expect(try library.store.documents(in: Set(DocumentState.allCases)).count == 1)
    if wasAway {
        // It is read again, but the decision of the user holds.
        #expect(after.state == .review && after.reasons.contains(.returnedByUndo) == isLeft)
    } else {
        #expect(after.state == before.state && after.reasons == before.reasons && model.requests.count == 1)
    }
    try library.expectConsistentIndex(library.store, [after.id])
}

/// Nobody can say which one it is.
@Test func takesNoneOfTwoScansThatAreGone() async throws {
    let library = try TestLibrary(), scene = library.scene(alone: { false })
    for name in ["Scan 1.pdf", "Scan 2.pdf"] { try library.addFile("_Inbox/\(name)", letter()) }
    try await scene.start()
    try await scene.advance(by: 5)
    for name in ["Scan 1.pdf", "Scan 2.pdf"] { try FileManager.default.removeItem(at: library.inbox.appending(path: name)) }
    for _ in 1...2 { try await scene.look() }
    try library.addFile("_Inbox/Other.pdf", letter())
    for _ in 1...2 { try await scene.look() }
    #expect(try scene.document("Other.pdf").state == .review)
    #expect(try library.store.documents(in: [.missing]).count == 2)
}

/// Each file needs an entry of its own.
@Test func twoCopiesOfAScanThatIsGoneAreTwoDocuments() async throws {
    let library = try TestLibrary(), scene = library.scene(alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await scene.start()
    try await scene.advance(by: 5)
    let gone = try scene.document("Scan 1.pdf").id
    try FileManager.default.removeItem(at: library.inbox.appending(path: "Scan 1.pdf"))
    for _ in 1...2 { try await scene.look() }
    for name in ["Copy 1.pdf", "Copy 2.pdf"] { try library.addFile("_Inbox/\(name)", letter()) }
    for _ in 1...2 { try await scene.look() }
    let documents = try library.store.documents(in: [.review])
    // The second one does not take the entry away from the first one.
    #expect(documents.first { $0.location == .inbox(name: "Copy 1.pdf") }?.id == gone)
    #expect(Set(documents.map(\.location)) == [.inbox(name: "Copy 1.pdf"), .inbox(name: "Copy 2.pdf")])
    try library.expectConsistentIndex(library.store, documents.map(\.id))
}

/// Only a file that is nowhere can be the new one.
@Test func aNewScanOfTheSameSizeDoesNotHideWhereAnotherOneIs() async throws {
    let library = try TestLibrary(), scene = library.scene(alone: { false })
    try library.addFile("_Inbox/Scan 1.pdf", letter(1))
    try await scene.start()
    try await scene.advance(by: 5)
    try library.moveByHand("_Inbox/Scan 1.pdf", to: "A/Scan 1.pdf")
    try library.addFile("_Inbox/Scan 2.pdf", letter(2))
    // The new one can still change for 5 seconds.
    await scene.engine.triggered(.fileEvent)
    try await scene.rest()
    #expect(try scene.document("Scan 1.pdf").state == .filed)
}

/// Two scans of the same paper, and nobody has read them since the index was built again.
@Test func takesTwoFilesWithNewIDsAndUnknownContent() async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: "same", state: .filed)
    let other = try await library.addDocument(at: .folder(library.b.id, path: "y.pdf"), content: "same", state: .filed)
    for (id, path) in [(id, "A/x.pdf"), (other, "B/y.pdf")] {
        try desk.change(id) { ($0.sha256, $0.modified) = (nil, nil) }
        try desk.renew(path)
    }
    #expect(try await desk.librarian.compare().unchecked.isEmpty)
    try library.expectConsistentIndex(desk.store, [id, other])
}

/// A scan that went before anybody read it. Nobody knows its content, so it can never claim a file, whatever
/// the size says.
@Test func neverWaitsForAMissingScanThatNobodyHasRead() async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let gone = try await desk.scan("Scan 2.pdf", 2)
    try desk.change(gone) { ($0.state, $0.sha256, $0.modified) = (.missing, nil, nil) }
    try FileManager.default.removeItem(at: library.url.appending(path: "_Inbox/Scan 2.pdf"))
    try Data(letter(3).utf8).write(to: library.url.appending(path: "A/x.pdf"), options: .atomic)
    let report = try await desk.librarian.compare()
    #expect(report.changed == [id] && report.unchecked.isEmpty)
    try library.expectConsistentIndex(desk.store, [id])
    #expect(try desk.document(gone).state == .missing)
}

/// The search finds the old text until then, whatever size the new content has.
@Test(arguments: [letter(2), "longer than before: \(letter(2))"])
func saysThatAnEditedFileCannotBeRead(content: String) async throws {
    let desk = try ReviewDesk(), library = desk.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: letter(1), state: .filed)
    let first = try await desk.librarian.compare()
    #expect(first == ComparisonReport())
    try Data(content.utf8).write(to: library.url.appending(path: "A/x.pdf"))
    library.files.state.withLock { _ = $0.held.insert("x.pdf") }
    #expect(try await desk.librarian.compare() == ComparisonReport(unchecked: [id]))
    library.files.state.withLock { $0.held = [] }
    #expect(try await desk.librarian.compare() == ComparisonReport(changed: [id]))
}
