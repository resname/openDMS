import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// MARK: The new index

/// Says what is in the file, and remembers which ones it has read.
private final class Reader: TextRecognizer {
    let read = Mutex<[String]>([])
    let before: @Sendable (URL) async throws -> Void

    init(before: @escaping @Sendable (URL) async throws -> Void = { _ in }) { self.before = before }

    func recognize(_ file: URL) async throws -> [PageText] {
        read.withLock { $0.append(file.lastPathComponent.precomposedStringWithCanonicalMapping) }
        try await before(file)
        return [PageText(page: 1, text: String(decoding: try Data(contentsOf: file), as: UTF8.self), source: .ocr)]
    }
}

/// A library with files that the index does not know. There is no classifier that could be asked.
private struct Repair {
    let library: TestLibrary
    let reader: Reader
    let services: Services
    let folders: FolderService
    let librarian: Librarian
    var store: SQLiteStore { library.store }

    init(_ reader: Reader = Reader()) throws {
        library = try TestLibrary()
        self.reader = reader
        services = library.services()
        folders = FolderService(files: library.files, store: library.store, roots: library.roots, filer: services.filer)
        librarian = Librarian(
            files: library.files, store: library.store, roots: library.roots, filer: services.filer, recognizer: reader,
            clock: library.tick)
        for var folder in [library.a, library.b] {
            folder.fileID = try library.files.entry(at: library.url.appending(path: folder.path))?.fileID
            try store.save(folder)
        }
    }

    /// Checks that no file has changed, and that no content was asked for.
    func rebuild(sourceLocation: SourceLocation = #_sourceLocation) async throws -> RebuildReport {
        let paths = library.paths(), checksums = library.checksums(), shares = Mutex<[Double]>([])
        let report = try await librarian.rebuildIndex { share in shares.withLock { $0.append(share) } }
        #expect(library.paths() == paths && library.checksums() == checksums, sourceLocation: sourceLocation)
        #expect(library.files.state.withLock { $0.downloads }.isEmpty, sourceLocation: sourceLocation)
        let steps = shares.withLock { $0 }
        #expect(steps.first == 0 && steps.last == 1 && steps == steps.sorted(), sourceLocation: sourceLocation)
        return report
    }

    func documents() throws -> [Document] { try store.documents(in: Set(DocumentState.allCases)) }
    func document(named name: String) throws -> Document { try #require(try documents().first { $0.originalName == name }) }
}

/// As the app makes it. One file must not keep the repair from its end.
@Test func theRepairGivesUpOnATextThatNeverEnds() async throws {
    let gate = Gate(), time = TestTime(), repair = try Repair(Reader { file in
        if file.lastPathComponent == "1.pdf" { await gate.wait() }
    })
    for number in 1...2 { try repair.library.addFile("A/\(number).pdf", "text \(number)") }
    let librarian = Librarian(repair.library.parts(recognizer: repair.reader, time: time))
    let end = Task { try await librarian.rebuildIndex { _ in } }
    try await until("the text is read") { repair.reader.read.withLock { $0 } == ["1.pdf"] }
    // First the limit, then the time in which cancelled work may end.
    for _ in 1...2 {
        try await until("somebody looks at the clock") { time.clock.sleepers > 0 }
        time.advance(by: 30 * 60)
        try await Task.sleep(for: .milliseconds(30))
    }
    let report = try await end.value
    #expect(report.added == 2 && report.withoutText == 1 && report.isComplete)
    #expect(try repair.store.text(of: repair.document(named: "2.pdf").id).map(\.text) == ["text 2"])
    gate.open()
}

@Test func buildsTheIndexFromTheNames() async throws {
    let repair = try Repair(), library = repair.library
    try library.addFolder("A/2025")
    for path in [
        "A/2025/2025-03-01 Stadtwerke – Rechnung (2).pdf", "B/2024-12-31 Rechnung.PDF", "B/Scan von fru\u{308}her.jpg", "A/2024-01-02.pdf",
        // Not documents of the configured folders.
        "A/notes.txt", "A/.hidden.pdf", "_Inbox/Scan.pdf", "elsewhere.pdf",
    ] { try library.addFile(path, "text of \(path)") }

    #expect(try await repair.rebuild() == RebuildReport(added: 4))
    func metadata(_ sender: String?, _ date: String?, _ title: String) -> DocumentMetadata {
        DocumentMetadata(
            documentType: "", sender: sender, date: date.flatMap(CalendarDate.init(iso:)), referenceYear: nil, title: title, tags: [])
    }
    let bill = try repair.document(named: "2025-03-01 Stadtwerke – Rechnung (2).pdf")
    let item = try #require(try library.files.entry(at: library.url.appending(path: "A/2025/\(bill.originalName)")))
    #expect(bill == Document(
        id: bill.id, state: .filed, location: .folder(library.a.id, path: "2025/\(bill.originalName)"), originalName: bill.originalName,
        fileID: item.fileID, size: item.size, sha256: try await library.files.sha256(of: item.url), modified: item.modified, reasons: [],
        metadata: metadata("Stadtwerke", "2025-03-01", "Rechnung"), folderID: library.a.id, receivedAt: bill.receivedAt,
        filedAt: bill.receivedAt))
    #expect(abs(bill.receivedAt.timeIntervalSince(item.modified)) < 0.001)
    #expect(try repair.document(named: "2024-12-31 Rechnung.PDF").metadata == metadata(nil, "2024-12-31", "Rechnung"))
    #expect(try repair.document(named: "Scan von früher.jpg").metadata == metadata(nil, nil, "Scan von früher"))
    #expect(try repair.document(named: "2024-01-02.pdf").metadata == metadata(nil, nil, "2024-01-02"))

    #expect(try await repair.store.search("Stadtwerke", limit: 5).map(\.documentID) == [bill.id])
    #expect(try await repair.store.search("text 2025", limit: 5).map(\.documentID) == [bill.id])
    // Nothing to undo, and nothing that the app could have learned from.
    #expect(try repair.store.journal(before: nil, limit: 1).isEmpty && repair.store.confirmedFilings().isEmpty)
    #expect(try await repair.librarian.compare() == ComparisonReport())
    // A second run has nothing to do.
    let documents = try repair.documents()
    #expect(try await repair.rebuild() == RebuildReport() && repair.documents() == documents)
    #expect(repair.reader.read.withLock { $0.count } == 4)
}

@Test func addsPlaceholdersByNameAndReadsThemLater() async throws {
    let repair = try Repair(), library = repair.library
    for name in ["cloud.pdf", "local.pdf"] { try library.addFile("A/\(name)", "text") }
    try library.files.makePlaceholder(library.url.appending(path: "A/cloud.pdf"))
    #expect(try await repair.rebuild() == RebuildReport(added: 2, withoutText: 1))
    #expect(repair.reader.read.withLock { $0 } == ["local.pdf"])
    let cloud = try repair.document(named: "cloud.pdf")
    #expect(try cloud.sha256 == nil && repair.store.text(of: cloud.id).isEmpty)
    // By the file ID, because nobody knows the content.
    try library.moveByHand("A/cloud.pdf", to: "B/cloud.pdf")
    #expect(try await repair.librarian.compare() == ComparisonReport(moved: [cloud.id]))

    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await repair.rebuild() == RebuildReport())
    #expect(try repair.document(named: "cloud.pdf").sha256 != nil && repair.store.text(of: cloud.id).count == 1)
}

/// In small portions, so that the engine can do something else in between.
@Test func readsTheTextsThatAreMissing() async throws {
    let repair = try Repair(), library = repair.library
    var ids: [DocumentID] = []
    for number in 1...5 {
        ids.append(try await library.addDocument(at: .folder(library.a.id, path: "\(number).pdf"), content: "text \(number)", state: .filed))
    }
    try repair.store.saveText([PageText(page: 1, text: "known", source: .ocr)], for: ids[1])
    try library.files.makePlaceholder(library.url.appending(path: "A/3.pdf"))
    let inInbox = try await library.addDocument()

    let first = try await repair.librarian.readTexts(after: nil, atMost: 2)
    #expect(first == TextPortion(read: 1, unread: 1, last: ids[2]))
    #expect(repair.reader.read.withLock { $0 } == ["1.pdf"])
    #expect(try await repair.librarian.readTexts(after: first.last, atMost: 2) == TextPortion(read: 2, unread: 0, last: ids[4]))
    #expect(try await repair.librarian.readTexts(after: ids[4], atMost: 2) == TextPortion())
    library.files.state.withLock { $0.placeholders = [] }
    #expect(try await repair.librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 1, unread: 0, last: ids[2]))
    #expect(try ids.allSatisfy { try repair.store.text(of: $0).count == 1 } && repair.store.text(of: inInbox).isEmpty)
    #expect(try await repair.store.search("text 3", limit: 5).map(\.documentID) == [ids[2]])
}

/// Its text was of the old content, see `ComparisonReport.changed`.
@Test func readsTheNewTextOfAnEditedDocument() async throws {
    let repair = try Repair(), library = repair.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: "old", state: .filed)
    try repair.store.saveText([PageText(page: 1, text: "old", source: .ocr)], for: id)
    try Data("another one".utf8).write(to: library.url.appending(path: "A/x.pdf"))
    #expect(try await repair.librarian.compare() == ComparisonReport(changed: [id]))
    #expect(try await repair.librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 1, unread: 0, last: id))
    #expect(try await repair.store.search("another", limit: 5).map(\.documentID) == [id])
    try library.expectConsistentIndex(repair.store, [id])
}

/// A comparison finds another content while the old text waits to be saved.
@Test func doesNotBringBackAnOldText() async throws {
    let store = Mutex<(SQLiteStore, DocumentID)?>(nil)
    let repair = try Repair(Reader { _ in
        guard let (store, id) = store.withLock({ $0 }), var document = try store.document(id) else { return }
        document.sha256 = "new"
        try store.saveWithoutText(document)
    })
    let id = try await repair.library.addDocument(at: .folder(repair.library.a.id, path: "x.pdf"), state: .filed)
    store.withLock { $0 = (repair.store, id) }
    #expect(try await repair.librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 0, unread: 1, last: id))
    #expect(try repair.store.text(of: id).isEmpty && repair.store.document(id)?.sha256 == "new")
}

/// Without waiting for the model, so nobody has read the document.
@Test func readsADocumentThatTheUserFiledAtOnce() async throws {
    let repair = try Repair(), library = repair.library, id = try await library.addDocument(content: "invoice")
    _ = try await repair.services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    #expect(try await repair.librarian.readTexts(after: nil, atMost: 9) == TextPortion(read: 1, unread: 0, last: id))
    #expect(try await repair.store.search("invoice", limit: 5).map(\.documentID) == [id])
}

@Test(.timeLimit(.minutes(1))) func readingTextsCanBeCancelled() async throws {
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
    let repair = try Repair(Reader { _ in
        signal.yield()
        try await Task.sleep(for: .seconds(60))
    })
    let id = try await repair.library.addDocument(at: .folder(repair.library.a.id, path: "x.pdf"), state: .filed)
    let task = Task.detached { [librarian = repair.librarian] in try await librarian.readTexts(after: nil, atMost: 9) }
    for await _ in started { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try repair.store.text(of: id).isEmpty)
}

// MARK: After a replacement

/// What is known about the time before it does not come back with the first new document.
@Test func saysWhatIsLostUntilTheUserKnows() async throws {
    let repair = try Repair(), library = repair.library, date = library.tick()
    try repair.store.write { db in
        try db.execute(
            sql: "INSERT INTO replacement (replaced_at, cause, has_all_folders, is_rebuilt, is_confirmed) VALUES (?, 'damaged', 1, 0, 0)",
            arguments: [date.timeIntervalSinceReferenceDate])
    }
    func replacement(isRebuilt: Bool) -> DatabaseReplacement {
        DatabaseReplacement(date: date, cause: .damaged, hasAllFolders: true, isRebuilt: isRebuilt)
    }
    let id = try await library.addDocument()
    _ = try await repair.services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    try library.addFolder("A/Closed")
    library.files.state.withLock { $0.unreadable = ["Closed"] }
    var report = try await repair.rebuild()
    #expect(report.replacement == replacement(isRebuilt: false) && !report.hasUndoHistory && !report.hasConfirmedFilings)

    library.files.state.withLock { $0.unreadable = [] }
    for _ in 0..<2 {
        report = try await repair.rebuild()
        #expect(report.replacement == replacement(isRebuilt: true) && !report.hasUndoHistory && !report.hasConfirmedFilings)
    }
    try repair.store.confirmReplacement()
    report = try await repair.rebuild()
    #expect(report.replacement == nil && report.hasUndoHistory && report.hasConfirmedFilings)
}

/// The user has to add them first.
@Test func isNotRebuiltWithoutFolders() async throws {
    let repair = try Repair()
    try repair.store.write {
        try $0.execute(sql: "INSERT INTO replacement (replaced_at, cause, has_all_folders, is_rebuilt, is_confirmed) VALUES (0, 'damaged', 0, 0, 0)")
    }
    for var folder in try repair.store.folders() {
        folder.isActive = false
        try repair.store.save(folder)
    }
    #expect(try await repair.rebuild().replacement?.isRebuilt == false)
}

/// Otherwise the moved file would be a second document.
@Test func comparesBeforeItAddsAnything() async throws {
    let repair = try Repair(), library = repair.library
    let id = try await library.addDocument(at: .folder(library.a.id, path: "x.pdf"), content: "1", state: .filed)
    try library.moveByHand("A/x.pdf", to: "B/y.pdf")
    let file = library.url.appending(path: "B/y.pdf")
    try Data(contentsOf: file).write(to: file, options: .atomic)
    let report = try await repair.rebuild()
    #expect(report.added == 0 && report.comparison == ComparisonReport(moved: [id]))
    #expect(try repair.documents().map(\.id) == [id])
}

/// Names take a moment, texts take long, and a file that is only in iCloud takes nothing.
@Test func theProgressFollowsTheWork() async throws {
    func shares(local: Int, inICloud: Int) async throws -> [Double] {
        let repair = try Repair(), shares = Mutex<[Double]>([])
        for number in 0..<local { try repair.library.addFile("A/\(number).pdf") }
        for number in 0..<inICloud {
            try repair.library.addFile("B/\(number).pdf")
            try repair.library.files.makePlaceholder(repair.library.url.appending(path: "B/\(number).pdf"))
        }
        _ = try await repair.librarian.rebuildIndex { share in shares.withLock { $0.append(share) } }
        return shares.withLock { $0 }
    }
    func contains(_ shares: [Double], _ share: Double) -> Bool { shares.contains { abs($0 - share) < 0.02 } }
    let onlyNames = try await shares(local: 0, inICloud: 4)
    #expect(contains(onlyNames, 0.25) && contains(onlyNames, 0.5) && contains(onlyNames, 0.75))
    let both = try await shares(local: 2, inICloud: 2)
    #expect(both[4] < 0.1 && contains(both, 0.5))
}

@Test func aFileThatCannotBeReadDoesNotStopTheOthers() async throws {
    let reader = Reader { file in
        if file.lastPathComponent == "1.pdf" { throw TextRecognitionError.damaged }
        if file.lastPathComponent == "2.pdf" { throw FileStoreError.accessLost }
    }
    let repair = try Repair(reader)
    for number in 1...3 { try repair.library.addFile("A/\(number).pdf") }
    #expect(try await repair.rebuild() == RebuildReport(added: 3, withoutText: 2))
}

/// Nobody can say if the files in the folder belong to it, or if it is another one with its name.
@Test func leavesAFolderOutThatIsNotSettled() async throws {
    let repair = try Repair(), library = repair.library
    try library.moveByHand("A", to: "C")
    try library.addFolder("A")
    for path in ["A/x.pdf", "B/y.pdf", "C/z.pdf"] { try library.addFile(path) }
    #expect(try await repair.rebuild() == RebuildReport(added: 1, unsettledFolders: [library.a.id]))

    _ = try await repair.folders.relocate(library.a.id, to: library.url.appending(path: "C"))
    #expect(try await repair.rebuild() == RebuildReport(added: 1))
    #expect(try repair.document(named: "z.pdf").location == .folder(library.a.id, path: "z.pdf"))
}

@Test func addsTheRestAfterAnIncompleteSearch() async throws {
    let repair = try Repair(), library = repair.library
    try library.addFolder("A/Closed")
    for path in ["A/Closed/x.pdf", "B/y.pdf"] { try library.addFile(path) }
    library.files.state.withLock { $0.unreadable = ["Closed"] }
    #expect(try await repair.rebuild() == RebuildReport(added: 1, isComplete: false))
    library.files.state.withLock { $0.unreadable = [] }
    #expect(try await repair.rebuild() == RebuildReport(added: 1))
}

@Test func addsNothingWithoutTheLibrary() async throws {
    let repair = try Repair(), library = repair.library
    try library.addFile("A/x.pdf")
    try FileManager.default.moveItem(at: library.inbox, to: library.root.appending(path: "gone"))
    await #expect(throws: FilingError.store(.notFound)) { try await repair.librarian.rebuildIndex { _ in } }
    #expect(try repair.documents().isEmpty)
}

/// Documents that the index knows stay as they are, with what the user has confirmed.
@Test func addsOnlyWhatIsMissingInTheIndex() async throws {
    let repair = try Repair(), library = repair.library
    let id = try await library.addDocument(at: .inbox(name: "Scan.pdf"))
    let metadata = DocumentMetadata(documentType: "Rechnung", sender: "A", date: nil, referenceYear: nil, title: "T", tags: ["x"])
    try repair.store.save(Decision(
        documentID: id, folderID: library.a.id, metadata: metadata, folderCorrect: true, dateCorrect: true, senderCorrect: true,
        decidedAt: library.tick()))
    let filed = try await repair.services.filer.move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    try library.addFile("A/y.pdf")
    #expect(try await repair.rebuild() == RebuildReport(added: 1))
    #expect(try repair.store.document(id) == filed && repair.documents().count == 2)
}

@Test(.timeLimit(.minutes(1))) func canBeCancelledAndContinued() async throws {
    let (started, signal) = AsyncStream.makeStream(of: Void.self), isBlocking = Mutex(true)
    let repair = try Repair(Reader { _ in
        guard isBlocking.withLock({ $0 }) else { return }
        signal.yield()
        try await Task.sleep(for: .seconds(60))
    })
    for number in 1...3 { try repair.library.addFile("A/\(number).pdf") }
    let task = Task.detached { [librarian = repair.librarian] in try await librarian.rebuildIndex { _ in } }
    for await _ in started { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try repair.documents().count == 3)
    isBlocking.withLock { $0 = false }
    #expect(try await repair.rebuild() == RebuildReport())
    #expect(try repair.documents().allSatisfy { try $0.sha256 != nil && repair.store.text(of: $0.id).count == 1 })
}

/// The user replaces a file while it is read.
@Test func doesNotSaveTheTextOfAnotherFile() async throws {
    let repair = try Repair(Reader { file in
        guard file.lastPathComponent == "x.pdf" else { return }
        let other = file.deletingLastPathComponent().appending(path: "y.pdf")
        for (old, new) in [(file, "kept.pdf"), (other, "x.pdf")] {
            try FileManager.default.moveItem(at: old, to: file.deletingLastPathComponent().appending(path: new))
        }
    })
    for (name, text) in [("x.pdf", "first"), ("y.pdf", "the second")] { try repair.library.addFile("A/\(name)", text) }
    let report = try await repair.librarian.rebuildIndex { _ in }
    #expect(report == RebuildReport(added: 2, withoutText: 2))
    #expect(try repair.documents().allSatisfy { try repair.store.text(of: $0.id).isEmpty && $0.sha256 == nil })
    let all = Set(try repair.documents().map(\.id))
    #expect(Set(try await repair.librarian.compare().moved) == all)
}
