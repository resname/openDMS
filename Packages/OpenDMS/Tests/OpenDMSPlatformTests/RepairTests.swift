import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

// MARK: The damaged database

/// A folder for databases of its own.
private final class Databases {
    let folder = URL.temporaryDirectory.appending(path: "RepairTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    var url: URL { folder.appending(path: "openDMS.sqlite") }
    let date = Date(timeIntervalSince1970: 1_798_800_000)
    let a = Folder(id: FolderID(), path: "A", fileID: .max - 1, details: "All about A", subfolderPerYear: true, isActive: true)
    let lost = Folder(
        id: FolderID(), path: "", fileID: 7, details: "B", subfolderPerYear: false, isActive: false, lostPath: "B")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Without the logs, which SQLite can leave behind.
    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
            .filter { $0.hasSuffix(".sqlite") }
    }
    func data(_ name: String = "openDMS.sqlite") throws -> Data { try Data(contentsOf: folder.appending(path: name)) }

    func file(_ ending: String) -> URL { folder.appending(path: "openDMS.sqlite\(ending)") }

    /// With two folders and many documents that have a text.
    func fill(closing: Bool = true) throws -> SQLiteStore {
        let store = try SQLiteStore(url: url)
        for folder in [a, lost] { try store.save(folder) }
        for number in 0..<200 {
            let id = DocumentID()
            try store.save(Document(
                id: id, state: .filed, location: .folder(a.id, path: "\(number).pdf"), originalName: "\(number).pdf",
                fileID: UInt64(number), size: 1, sha256: nil, reasons: [], metadata: nil, folderID: a.id, receivedAt: date, filedAt: date))
            try store.saveText([PageText(page: 1, text: String(repeating: "word \(number) ", count: 300), source: .ocr)], for: id)
        }
        if closing { store.close() }
        return store
    }

    /// Leaves the first pages alone, because the tables are described there, and with them the folders.
    func damage() throws {
        let file = try FileHandle(forUpdating: url), size = try file.seekToEnd()
        try file.seek(toOffset: size / 2)
        try file.write(contentsOf: Data(repeating: 0xA5, count: Int(size / 2)))
        try file.close()
    }

    func open() throws -> SQLiteStore { try SQLiteStore.open(at: url) }
    func setAside() throws -> SQLiteStore { try SQLiteStore.setAsideAndCreate(at: url, now: date) }
}

@Test func opensADatabaseThatIsFine() throws {
    let databases = try Databases()
    try databases.open().close()
    #expect(try databases.names() == ["openDMS.sqlite"])
    _ = try databases.fill()
    let store = try databases.open()
    #expect(try store.folders() == [databases.a, databases.lost] && store.documents(in: [.filed]).count == 200)
    store.close()
}

/// Without its log, as a backup can leave it.
@Test(arguments: [false, true], [false, true]) func noticesADamagedDatabaseAndChangesNothing(isNoDatabase: Bool, hasLog: Bool) throws {
    let databases = try Databases()
    _ = try databases.fill()
    if !hasLog {
        for ending in ["-wal", "-shm"] {
            try FileManager.default.removeItem(at: databases.folder.appending(path: "openDMS.sqlite\(ending)"))
        }
        try databases.open().close()
        for ending in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: databases.folder.appending(path: "openDMS.sqlite\(ending)"))
        }
    }
    if isNoDatabase { try Data(repeating: 0xA5, count: 20_000).write(to: databases.url) } else { try databases.damage() }
    let before = try databases.data()
    #expect(throws: StoreError.damaged) { try databases.open() }
    #expect(try databases.data() == before)
}

@Test func keepsTheDamagedDatabaseAndSavesTheFolders() throws {
    let databases = try Databases()
    for name in ["openDMS-damaged-2027-01-01.sqlite", "openDMS-damaged-2027-01-01 (2).sqlite"] {
        _ = try databases.fill()
        try databases.damage()
        let before = try databases.data()
        let store = try databases.setAside()
        #expect(try store.folders() == [databases.a, databases.lost])
        #expect(try store.documents(in: Set(DocumentState.allCases)).isEmpty && store.journal(before: nil, limit: 1).isEmpty)
        #expect(try store.decisions().isEmpty && databases.data(name) == before)
        store.close()
        try databases.open().close()
        // For the second round.
        try FileManager.default.removeItem(at: databases.url)
    }
    #expect(try databases.names() == ["openDMS-damaged-2027-01-01 (2).sqlite", "openDMS-damaged-2027-01-01.sqlite"])
}

@Test func keepsAFileThatIsNoDatabase() throws {
    let databases = try Databases(), garbage = Data(repeating: 0xA5, count: 20_000)
    try garbage.write(to: databases.url)
    let store = try databases.setAside()
    #expect(try store.folders().isEmpty && databases.data("openDMS-damaged-2027-01-01.sqlite") == garbage)
    store.close()
}

@Test func createsADatabaseIfThereIsNone() throws {
    let databases = try Databases(), store = try databases.setAside()
    #expect(try store.folders().isEmpty)
    store.close()
    #expect(try databases.names() == ["openDMS.sqlite"])
}

/// The newest changes are in a second file until SQLite moves them into the first one.
@Test func keepsTheNewestChangesOfTheDamagedDatabase() throws {
    let source = try Databases(), databases = try Databases()
    let store = try source.fill(closing: false)
    // As the end of the app leaves them.
    for ending in ["", "-wal"] {
        try FileManager.default.copyItem(
            at: source.folder.appending(path: "openDMS.sqlite\(ending)"), to: databases.folder.appending(path: "openDMS.sqlite\(ending)"))
    }
    store.close()
    let log = try databases.data("openDMS.sqlite-wal")
    #expect(log.count > 100_000)

    let new = try databases.setAside()
    #expect(try new.folders() == [source.a, source.lost])
    new.close()
    #expect(try databases.data("openDMS-damaged-2027-01-01.sqlite-wal") == log)
    let old = try SQLiteStore(url: databases.folder.appending(path: "openDMS-damaged-2027-01-01.sqlite"))
    #expect(try old.documents(in: [.filed]).count == 200)
    old.close()
    let again = try databases.open()
    #expect(try again.documents(in: [.filed]).isEmpty)
    again.close()
}

/// The app ends after any step. The damaged database and its log are complete at every moment, next to
/// each other, and nothing of them is removed before the same content is on the disk somewhere else.
@Test func neverLosesTheDamagedDatabase() throws {
    struct Crash: Error {}
    var steps = 0, isFinished = false
    while !isFinished {
        let source = try Databases(), databases = try Databases()
        let store = try source.fill(closing: false)
        let endings = ["", "-wal", "-shm"]
        for ending in endings { try source.data("openDMS.sqlite\(ending)").write(to: databases.file(ending)) }
        store.close()
        let old = try endings.map { try databases.data("openDMS.sqlite\($0)") }

        var count = 0, synced: [Data] = []
        func check(_ place: Comment) throws {
            let isComplete = ["openDMS", "openDMS-damaged-2027-01-01"].contains { name in
                // SQLite can build the last one again.
                zip(endings, old).dropLast().allSatisfy { ending, data in (try? databases.data("\(name).sqlite\(ending)")) == data }
            }
            #expect(isComplete, place)
        }
        func step(_ step: SQLiteStore.RepairStep) throws {
            switch step {
            case .synced(let file): synced.append(try Data(contentsOf: file))
            case .willRemove(let file): #expect(try synced.contains(Data(contentsOf: file)), "removes \(file.lastPathComponent)")
            case .moved: break
            }
            try check("after step \(count)")
            if count == steps { throw Crash() }
            count += 1
        }
        do {
            try SQLiteStore.setAsideAndCreate(at: databases.url, now: databases.date, step: step).close()
            isFinished = true
        } catch is Crash {
            // What the next start does. The new one can have its place already, or get it now.
            let next = try SQLiteStore.open(at: databases.url), isNew = try next.documents(in: [.filed]).isEmpty
            #expect(try next.folders() == [source.a, source.lost])
            next.close()
            if !isNew { try databases.setAside().close() }
        }
        let new = try databases.open()
        #expect(try new.folders() == [source.a, source.lost] && new.documents(in: [.filed]).isEmpty, "after step \(steps)")
        new.close()
        // If only a copy of the log was there, the second attempt has taken another name.
        let names = try databases.names().filter { $0.contains("-damaged-") }
        #expect(names.count == 1, "after step \(steps)")
        let damaged = try SQLiteStore(url: databases.folder.appending(path: try #require(names.first)))
        #expect(try damaged.documents(in: [.filed]).count == 200, "after step \(steps)")
        damaged.close()
        steps += 1
    }
    // Two copies, the old one, two removed files and the new one.
    #expect(steps > 6)
}

/// Nobody knows where this log belongs, so it is kept as well.
@Test func keepsALogWithoutACopy() throws {
    let databases = try Databases()
    try databases.fill().close()
    try FileManager.default.moveItem(at: databases.url, to: databases.folder.appending(path: "openDMS-new.sqlite"))
    let log = Data("the only one".utf8)
    try log.write(to: databases.file("-wal"))
    try SQLiteStore.open(at: databases.url, now: databases.date).close()
    #expect(try databases.data("openDMS-damaged-2027-01-01.sqlite-wal") == log)
}

/// The app ended after the damaged database got its new name, and before the new one had its place.
@Test func finishesAnInterruptedReplacement() throws {
    let databases = try Databases(), other = try Databases()
    _ = try databases.fill()
    try databases.damage()
    databases.setAsideAndClose()
    try FileManager.default.moveItem(at: databases.url, to: databases.folder.appending(path: "openDMS-new.sqlite"))
    // Changes of the damaged one. They must not get into the new one.
    let store = try other.fill(closing: false)
    try other.data("openDMS.sqlite-wal").write(to: databases.folder.appending(path: "openDMS.sqlite-wal"))
    store.close()

    let new = try databases.open()
    #expect(try new.folders() == [databases.a, databases.lost] && new.documents(in: [.filed]).isEmpty)
    new.close()
    #expect(try databases.names() == ["openDMS-damaged-2027-01-01.sqlite", "openDMS.sqlite"])
}

/// It ended before that. The damaged one is still there, and the unfinished new one does not matter.
@Test func startsAnInterruptedReplacementAgain() throws {
    let databases = try Databases()
    _ = try databases.fill()
    try databases.damage()
    try Data("unfinished".utf8).write(to: databases.folder.appending(path: "openDMS-new.sqlite"))
    #expect(throws: StoreError.damaged) { try databases.open() }
    databases.setAsideAndClose()
    #expect(try databases.names() == ["openDMS-damaged-2027-01-01.sqlite", "openDMS.sqlite"])
}

extension Databases {
    fileprivate func setAsideAndClose() {
        do { try setAside().close() } catch { Issue.record(error) }
    }
}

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
        fileID: item.fileID, size: item.size, sha256: try await library.files.sha256(of: item.url), reasons: [],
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
    #expect(try await repair.rebuild() == RebuildReport(added: 1, hasUndoHistory: true, hasConfirmedFilings: true))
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
