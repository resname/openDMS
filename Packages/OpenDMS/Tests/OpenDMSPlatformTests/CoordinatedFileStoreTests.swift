import CryptoKit
import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// An empty folder that disappears with the test.
private final class TestFolder {
    let url = URL.temporaryDirectory.appending(
        path: "CoordinatedFileStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// The location of a name. Creates nothing.
    subscript(_ name: String) -> URL { url.appending(path: name) }

    @discardableResult
    func add(_ name: String, _ content: String = "content") throws -> URL {
        try Data(content.utf8).write(to: self[name], options: .withoutOverwriting)
        return self[name]
    }

    func addFolder(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: self[name], withIntermediateDirectories: false)
        return self[name]
    }

    func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: url.path())) }
}

private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
private func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }

private let store = CoordinatedFileStore()

// MARK: Moving

@Test func movesAFileAndKeepsItsID() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf"), target = try folder.addFolder("B").appending(path: "b.pdf")
    let before = try #require(try store.entry(at: source))

    try await store.moveExclusively(from: source, to: target)

    let after = try #require(try store.entry(at: target))
    #expect(after.fileID == before.fileID && after.size == before.size && after.modified == before.modified)
    #expect(try store.entry(at: source) == nil)
    #expect(try text(target) == "content")
}

@Test(arguments: ["b.pdf", "B.PDF"])
func refusesATakenName(target: String) async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf", "first"), taken = try folder.add("b.pdf", "second")
    await #expect(throws: FileStoreError.nameTaken) { try await store.moveExclusively(from: source, to: folder[target]) }
    #expect(try text(source) == "first")
    #expect(try text(taken) == "second")
}

@Test func refusesATakenNameInOtherUnicodeForm() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf", "first")
    let taken = folder.url.path() + "Beh\u{F6}rde.pdf"
    #expect(FileManager.default.createFile(atPath: taken, contents: Data("second".utf8)))
    await #expect(throws: FileStoreError.nameTaken) {
        try await store.moveExclusively(from: source, to: folder["Beho\u{308}rde.pdf"])
    }
    #expect(try text(source) == "first")
}

/// Also an empty folder and a link that points nowhere are never replaced.
@Test func refusesTheNameOfAFolderOrALink() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf"), other = try folder.addFolder("B")
    try FileManager.default.createSymbolicLink(at: folder["link.pdf"], withDestinationURL: folder["missing"])
    for target in [other, folder["link.pdf"]] {
        await #expect(throws: FileStoreError.nameTaken) { try await store.moveExclusively(from: source, to: target) }
    }
    #expect(try folder.names() == ["a.pdf", "B", "link.pdf"])
}

@Test func reportsAMissingSourceOrTargetFolderAsNotFound() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    await #expect(throws: FileStoreError.notFound) {
        try await store.moveExclusively(from: source, to: folder["missing/a.pdf"])
    }
    await #expect(throws: FileStoreError.notFound) {
        try await store.moveExclusively(from: folder["missing.pdf"], to: folder["b.pdf"])
    }
    #expect(try folder.names() == ["a.pdf"])
}

@Test func renamesFoldersAndChangesOnlyTheCase() async throws {
    let folder = try TestFolder()
    let old = try folder.addFolder("versicherung")
    try folder.add("versicherung/a.pdf")
    let id = try store.entry(at: old)?.fileID
    let new = folder.url.appending(path: "Versicherung", directoryHint: .isDirectory)
    try await store.moveExclusively(from: old, to: new)
    #expect(try folder.names() == ["Versicherung"])
    #expect(try store.entry(at: new)?.fileID == id)
    #expect(try text(folder["Versicherung/a.pdf"]) == "content")
}

@Test(arguments: ["Beh\u{F6}rde.pdf", "BEH\u{D6}RDE.pdf"])
func changesOnlyTheUnicodeFormAndTheCase(name: String) async throws {
    let folder = try TestFolder()
    let onDisk = "Beho\u{308}rde.pdf"
    #expect(FileManager.default.createFile(atPath: folder.url.path() + onDisk, contents: Data("content".utf8)))
    #expect(try folder.names().map(scalars) == [scalars(onDisk)])
    let id = try #require(try store.entry(at: folder[onDisk])).fileID

    try await store.moveExclusively(from: folder[onDisk], to: folder[name])

    #expect(try folder.names().map(scalars) == [scalars(name)])
    #expect(try store.entry(at: folder[name])?.fileID == id)
    #expect(try text(folder[name]) == "content")
}

/// No error, although nothing moves and the name is taken by the file itself.
@Test func acceptsAMoveOntoItsOwnPath() async throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf")
    let before = try store.entry(at: file)
    try await store.moveExclusively(from: file, to: file)
    #expect(try store.entry(at: file) == before)
    #expect(try folder.names() == ["a.pdf"])
    #expect(try text(file) == "content")
}

/// U+FDD0. Swift does not accept it in a literal.
private let nonCharacter = String(Unicode.Scalar(UInt32(0xFDD0))!)

/// Whatever the model answers, the file system must accept the name.
@Test(arguments: [
    "\u{378}", nonCharacter, "\u{FFFF}", "\u{10FFFF}", "\u{E000}", "\u{0}", "/", ":", "\u{202E}", "\u{301}", "👨‍👩‍👧",
])
func storesEveryNameOfTheFileNamer(text: String) async throws {
    let folder = try TestFolder()
    for (number, title) in ["Titel\(text)", "\(text)Titel", text, String(repeating: "x\(text)", count: 200)].enumerated() {
        let metadata = DocumentMetadata(
            documentType: "", sender: "A\(text)B", date: CalendarDate(iso: "2026-03-14"), referenceYear: nil,
            title: title, tags: [])
        let name = FileNamer.name(for: metadata, originalName: "Scan.pdf")
        for name in [name, FileNamer.withSuffix(name, 2)] {
            let source = try folder.add("Scan \(number).pdf")
            let target = try folder.addFolder(UUID().uuidString)
            try await store.moveExclusively(from: source, to: target.appending(path: name))
            #expect(try store.list(target).map { scalars($0.url.lastPathComponent.precomposedStringWithCanonicalMapping) }
                == [scalars(name)])
        }
    }
}

/// A file URL always holds decomposed names. The name on disk must be the composed one.
@Test func writesComposedNames() async throws {
    let folder = try TestFolder()
    try await store.moveExclusively(from: try folder.add("a.pdf"), to: folder["Beh\u{F6}rde.pdf"])
    #expect(try folder.names().map(scalars) == [scalars("Beh\u{F6}rde.pdf")])
    try store.createDirectory(folder["Geb\u{FC}hren"])
    #expect(try folder.names().map(scalars).contains(scalars("Geb\u{FC}hren")))
}

@Test(arguments: [
    (EEXIST, FileStoreError.nameTaken), (ENOENT, .notFound),
    (ENOTSUP, .exclusiveRenameUnsupported), (EINVAL, .exclusiveRenameUnsupported),
    (ENOSPC, .noSpace), (EDQUOT, .noSpace), (EPERM, .accessLost), (EACCES, .accessLost),
    (EDEADLK, .notLocal), (EXDEV, .other(EXDEV)), (EIO, .other(EIO)), (EROFS, .other(EROFS)),
])
func reportsEveryFailureAndTriesNothingElse(number: Int32, expected: FileStoreError) async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    let calls = Mutex(0)
    let store = CoordinatedFileStore { _, _ in
        calls.withLock { $0 += 1 }
        return number
    }
    await #expect(throws: expected) { try await store.moveExclusively(from: source, to: folder["b.pdf"]) }
    #expect(calls.withLock { $0 } == 1)
    #expect(try folder.names() == ["a.pdf"])
    #expect(try text(source) == "content")
}

/// A C string ends at the first null character, so the file would get another name.
@Test func refusesLocationsThatAreNoPath() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    for target in [folder["b\u{0}c.pdf"], URL(string: "https://example.com/b.pdf")!] {
        await #expect(throws: FileStoreError.other(EINVAL)) { try await store.moveExclusively(from: source, to: target) }
    }
    #expect(try folder.names() == ["a.pdf"])
}

/// Moves its file away when somebody else wants to write, as another app could do.
private final class MovingPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemOperationQueue = OperationQueue()
    private let location: Mutex<URL>
    private let target: URL
    var presentedItemURL: URL? { location.withLock { $0 } }

    init(_ url: URL, movesTo target: URL) {
        location = Mutex(url)
        self.target = target
    }

    func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        let source = location.withLock { $0 }
        if source != target {
            let coordinator = NSFileCoordinator(filePresenter: self)
            coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: [], error: nil) {
                try? FileManager.default.moveItem(at: $0, to: $1)
                coordinator.item(at: $0, didMoveTo: $1)
            }
            location.withLock { $0 = target }
        }
        writer(nil)
    }
}

@Test func followsAFileThatMovedWhileWaiting() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    let presenter = MovingPresenter(source, movesTo: folder["elsewhere.pdf"])
    NSFileCoordinator.addFilePresenter(presenter)
    defer { NSFileCoordinator.removeFilePresenter(presenter) }
    try await store.moveExclusively(from: source, to: folder["b.pdf"])
    #expect(try folder.names() == ["b.pdf"])
}

/// Many moves that wait for another app must not stop unrelated Swift tasks.
@Test func waitsOutsideTheCooperativeThreadPool() async throws {
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    let app = WritingApp()
    await app.hold(source)
    let targets = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { folder["\($0).pdf"] }
    let moved = await withTaskGroup(of: Bool.self) { group in
        for target in targets {
            group.addTask { (try? await store.moveExclusively(from: source, to: target)) != nil }
        }
        // Enough for every move to start waiting. Resuming here needs a free thread.
        try? await Task.sleep(for: .milliseconds(300))
        app.release()
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    #expect(app.wasReleasedInTime)
    #expect(moved >= 1)
    #expect(try folder.names().count == 1)
}

// MARK: Errors of the coordinator

@Test(arguments: [
    (CocoaError(.fileNoSuchFile) as NSError, FileStoreError.notFound),
    (CocoaError(.fileReadNoSuchFile) as NSError, .notFound),
    (CocoaError(.fileReadNoPermission) as NSError, .accessLost),
    (CocoaError(.fileWriteNoPermission) as NSError, .accessLost),
    (CocoaError(.fileWriteOutOfSpace) as NSError, .noSpace),
    (CocoaError(.fileWriteFileExists) as NSError, .nameTaken),
    (CocoaError(.ubiquitousFileUnavailable) as NSError, .notLocal),
    (CocoaError(.ubiquitousFileUbiquityServerNotAvailable) as NSError, .notLocal),
    (CocoaError(.userCancelled) as NSError, .other(ECANCELED)),
    (CocoaError(.fileWriteUnknown) as NSError, .other(512)),
    (CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)]) as NSError, .noSpace),
    (NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)), .accessLost),
    (NSError(domain: "Other", code: 7), .other(EIO)),
])
func translatesErrorsOfTheSystem(error: NSError, expected: FileStoreError) {
    #expect(FileStoreError(system: error) == expected)
}

/// Fails to save its changes, so the coordinator refuses to let anybody read.
private final class FailingPresenter: NSObject, NSFilePresenter, Sendable {
    let presentedItemOperationQueue = OperationQueue()
    let presentedItemURL: URL?
    init(_ url: URL) { presentedItemURL = url }
    func savePresentedItemChanges(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        completionHandler(CocoaError(.fileWriteOutOfSpace))
    }
}

@Test func reportsAnErrorOfTheCoordinator() async throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf")
    let presenter = FailingPresenter(file)
    NSFileCoordinator.addFilePresenter(presenter)
    defer { NSFileCoordinator.removeFilePresenter(presenter) }
    await #expect(throws: FileStoreError.noSpace) { try await store.sha256(of: file) }
}

// MARK: Waiting for another app

/// `.notLocal` is what everybody takes for "try again later".
@Test func givesUpWaitingForAnotherApp() async throws {
    let folder = try TestFolder(), file = try folder.add("a.pdf"), app = WritingApp()
    await app.hold(file)
    let access = CoordinatedAccess(waitLimit: 0.3), start = ContinuousClock.now
    await #expect(throws: FileStoreError.notLocal) { try await access.reduceContent(of: file, into: 0) { $0 += $1.count } }
    #expect(ContinuousClock.now - start >= .milliseconds(300))
    app.release()
    // Released only now, so the read did not simply wait until the other app was done.
    #expect(app.wasReleasedInTime)
    #expect(try await access.reduceContent(of: file, into: 0) { $0 += $1.count } == 7)
}

/// More than the system has threads for.
@Test func manyWaitingReadsAllGiveUp() async throws {
    let folder = try TestFolder(), file = try folder.add("a.pdf"), app = WritingApp()
    await app.hold(file)
    let access = CoordinatedAccess(waitLimit: 0.5)
    let givenUp = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<70 {
            group.addTask {
                do {
                    _ = try await access.reduceContent(of: file, into: 0) { $0 += $1.count }
                    return false
                } catch { return error as? FileStoreError == .notLocal }
            }
        }
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    app.release()
    #expect(givenUp == 70 && app.wasReleasedInTime)
}

@Test(arguments: [false, true])
func stopsWaitingWhenTheTaskIsCancelled(isCancelledBefore: Bool) async throws {
    let folder = try TestFolder(), file = try folder.add("a.pdf"), app = WritingApp()
    await app.hold(file)
    let read = Task {
        if isCancelledBefore { while !Task.isCancelled { await Task.yield() } }
        return try await store.sha256(of: file)
    }
    if !isCancelledBefore { try await Task.sleep(for: .milliseconds(300)) }
    read.cancel()
    await #expect(throws: FileStoreError.notLocal) { try await read.value }
    // Text recognition and the probe tell their callers what really happened.
    let content = Task { try await CoordinatedAccess().reduceContent(of: file, into: 0) { $0 += $1.count } }
    content.cancel()
    await #expect(throws: CancellationError.self) { try await content.value }
    app.release()
    #expect(app.wasReleasedInTime)
}

/// The limit is for the wait only. Reading a large file from a slow disk takes its time.
@Test func neverInterruptsAReadThatHasBegun() async throws {
    let folder = try TestFolder(), file = try folder.add("a.pdf")
    let count = try await CoordinatedAccess(waitLimit: 0.1).reduceContent(of: file, into: 0) {
        Thread.sleep(forTimeInterval: 0.5)
        $0 += $1.count
    }
    #expect(count == 7)
}

// MARK: Listing

@Test func listsOneLevelAndMarksHiddenItems() throws {
    let folder = try TestFolder()
    try folder.add("a.pdf", "12345")
    try folder.add(".DS_Store")
    var hidden = try folder.add("hidden.pdf")
    var values = URLResourceValues()
    values.isHidden = true
    try hidden.setResourceValues(values)
    _ = try folder.addFolder("B")
    try folder.add("B/deeper.pdf")
    _ = try folder.addFolder(".hidden")

    let entries = Dictionary(uniqueKeysWithValues: try store.list(folder.url).map { ($0.url.lastPathComponent, $0) })

    #expect(Set(entries.keys) == ["a.pdf", ".DS_Store", "hidden.pdf", "B", ".hidden"])
    #expect(Set(entries.values.filter(\.isHidden).map(\.url.lastPathComponent)) == [".DS_Store", "hidden.pdf", ".hidden"])
    #expect(Set(entries.values.filter(\.isDirectory).map(\.url.lastPathComponent)) == ["B", ".hidden"])
    #expect(entries.values.allSatisfy { $0.isLocal && !$0.hasConflict })
    let file = try #require(entries["a.pdf"])
    #expect(file.size == 5 && file.kind == .pdf)
    #expect(abs(file.modified.timeIntervalSinceNow) < 60)
    #expect(try store.entry(at: folder["a.pdf"]) == file)
}

@Test(arguments: [
    ("a.pdf", FileKind.pdf), ("a.PDF", .pdf), ("a.jpg", .jpeg), ("a.JPEG", .jpeg), ("a.png", .png), ("a.heic", .heic),
    ("a.tif", .tiff), ("a.tiff", .tiff), ("a.pages", nil), ("a.txt", nil), ("a", nil), ("a.pdf.download", nil),
] as [(String, FileKind?)])
func knowsTheKind(name: String, kind: FileKind?) throws {
    let folder = try TestFolder()
    #expect(try store.entry(at: folder.add(name))?.kind == kind)
}

/// None of these is a document, although each has the name of one.
@Test func reportsLinksAliasesAndPackagesWithoutAKind() throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf", "a long content"), other = try folder.addFolder("B")
    try folder.add("B/deeper.pdf")
    try FileManager.default.createSymbolicLink(at: folder["link.pdf"], withDestinationURL: file)
    try FileManager.default.createSymbolicLink(at: folder["dangling.pdf"], withDestinationURL: folder["missing"])
    try FileManager.default.createSymbolicLink(at: folder["linkedFolder"], withDestinationURL: other)
    try URL.writeBookmarkData(file.bookmarkData(options: .suitableForBookmarkFile), to: folder["alias.pdf"])
    _ = try folder.addFolder("package.pdf")
    #expect(mkfifo(folder["pipe.pdf"].path(), 0o600) == 0)

    let entries = Dictionary(uniqueKeysWithValues: try store.list(folder.url).map { ($0.url.lastPathComponent, $0) })
    #expect(entries.count == 8)
    #expect(entries.values.filter { $0.kind != nil }.map(\.url.lastPathComponent) == ["a.pdf"])
    #expect(Set(entries.values.filter(\.isDirectory).map(\.url.lastPathComponent)) == ["B", "package.pdf"])
    let link = try #require(try store.entry(at: folder["link.pdf"]))
    #expect(try link.fileID != store.entry(at: file)?.fileID)

    // Not even with a slash at the end, which makes the system follow a link.
    let linkedFolder = folder.url.appending(path: "linkedFolder", directoryHint: .isDirectory)
    #expect(try store.entry(at: linkedFolder)?.isDirectory == false)
    #expect(throws: FileStoreError.other(ENOTDIR)) { try store.list(linkedFolder) }
}

@Test func findsAFileInEitherUnicodeForm() throws {
    let folder = try TestFolder()
    for (onDisk, asked) in [("Beho\u{308}rde.pdf", "Beh\u{F6}rde.pdf"), ("Geb\u{FC}hr.pdf", "Gebu\u{308}hr.pdf")] {
        #expect(FileManager.default.createFile(atPath: folder.url.path() + onDisk, contents: nil))
        #expect(try store.entry(at: folder[asked]) != nil)
    }
    #expect(try store.list(folder.url).count == 2)
}

@Test func distinguishesMissingAndUnreadable() throws {
    let folder = try TestFolder()
    #expect(try store.entry(at: folder["missing.pdf"]) == nil)
    #expect(try store.entry(at: folder.add("a.pdf").appending(path: "b.pdf")) == nil)
    #expect(throws: FileStoreError.notFound) { try store.list(folder["missing"]) }
    #expect(throws: FileStoreError.other(ENOTDIR)) { try store.list(folder["a.pdf"]) }
    let closed = try folder.addFolder("closed")
    try folder.add("closed/a.pdf")
    #expect(chmod(closed.path(), 0) == 0)
    defer { chmod(closed.path(), 0o700) }
    #expect(throws: FileStoreError.accessLost) { try store.list(closed) }
    #expect(throws: FileStoreError.accessLost) { try store.entry(at: closed.appending(path: "a.pdf")) }
}

@Test func namesItemsThatCannotBeRead() throws {
    let folder = try TestFolder(), closed = try folder.addFolder("closed")
    try folder.add("closed/a.pdf")
    try folder.add("closed/.hidden")
    #expect(Set(try store.names(in: closed)) == ["a.pdf", ".hidden"])
    // Names can be read, but nothing about the items.
    #expect(chmod(closed.path(), 0o400) == 0)
    defer { chmod(closed.path(), 0o700) }
    #expect(Set(try store.names(in: closed)) == ["a.pdf", ".hidden"])
    #expect(throws: FileStoreError.accessLost) { try store.list(closed) }
    #expect(throws: FileStoreError.notFound) { try store.names(in: folder["missing"]) }
    #expect(throws: FileStoreError.other(ENOTDIR)) { try store.names(in: folder.add("a.pdf")) }
}

/// The type is known although the file cannot be opened.
@Test func neverOpensAFile() throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf")
    #expect(chmod(file.path(), 0) == 0)
    #expect(try store.entry(at: file)?.kind == .pdf)
    #expect(try store.list(folder.url).map(\.kind) == [.pdf])
}

@Test func switchesDownloadsOffOnlyWhileItWorks() async throws {
    @Sendable func policy() -> Int32 { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) }
    let folder = try TestFolder()
    let source = try folder.add("a.pdf")
    let before = policy()
    _ = try store.list(folder.url)
    _ = try store.entry(at: source)
    #expect(policy() == before)

    let during = Mutex<Int32>(-1)
    let store = CoordinatedFileStore { _, _ in
        during.withLock { $0 = policy() }
        return 0
    }
    try await store.moveExclusively(from: source, to: folder["b.pdf"])
    #expect(during.withLock { $0 } == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
}

/// Checksums and text recognition read like this.
@Test func switchesDownloadsOffWhileItReads() async throws {
    let folder = try TestFolder()
    let policies = try await CoordinatedAccess().reduceContent(of: folder.add("a.pdf"), into: [Int32]()) { policies, _ in
        policies.append(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD))
    }
    #expect(policies == [IOPOL_MATERIALIZE_DATALESS_FILES_OFF])
}

/// Real placeholders exist only in iCloud Drive and cannot be made in a test.
@Test func recognizesAPlaceholderByItsFlag() throws {
    var status = stat()
    status.st_mode = S_IFREG
    #expect(status.isLocal)
    try CoordinatedAccess.checkReadable(status)
    status.st_flags = UInt32(SF_DATALESS) | UInt32(UF_HIDDEN)
    #expect(!status.isLocal)
    #expect(throws: FileStoreError.notLocal) { try CoordinatedAccess.checkReadable(status) }
}

// MARK: Reading and folders

@Test(arguments: [0, 1, 1 << 20, (1 << 20) + 1, 3_000_000])
func computesTheChecksum(size: Int) async throws {
    let folder = try TestFolder()
    let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try data.write(to: folder["a.pdf"])
    let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    #expect(try await store.sha256(of: folder["a.pdf"]) == expected)
}

@Test func computesNoChecksumOfOtherThings() async throws {
    let folder = try TestFolder()
    try FileManager.default.createSymbolicLink(at: folder["link.pdf"], withDestinationURL: folder.add("a.pdf"))
    #expect(mkfifo(folder["pipe.pdf"].path(), 0o600) == 0)
    await #expect(throws: FileStoreError.notFound) { try await store.sha256(of: folder["missing.pdf"]) }
    for name in ["link.pdf", "pipe.pdf", ""] {
        await #expect(throws: FileStoreError.other(EFTYPE)) { try await store.sha256(of: folder[name]) }
    }
}

/// Whether the disk keeps it shows only a power failure.
@Test func flushesFilesAndFolders() async throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf"), inner = try folder.addFolder("B"), before = try store.entry(at: file)
    // What is gone by now does not matter.
    try await store.flush([file, folder["missing/deeper"], folder["missing"], inner, folder.url])
    try await store.flush([folder["missing"]])
    try await store.flush([])
    #expect(try store.entry(at: file) == before)
    #expect(try folder.names() == ["a.pdf", "B"])
}

@Test func reportsWhatCannotBeFlushed() async throws {
    let folder = try TestFolder()
    let file = try folder.add("a.pdf")
    try FileManager.default.createSymbolicLink(at: folder["link.pdf"], withDestinationURL: file)
    #expect(mkfifo(folder["pipe.pdf"].path(), 0o600) == 0)
    #expect(chmod(file.path(), 0) == 0)
    await #expect(throws: FileStoreError.accessLost) { try await store.flush([file, folder.url]) }
    // Follows no link and waits for no pipe.
    await #expect(throws: FileStoreError.other(ELOOP)) { try await store.flush([folder["link.pdf"], folder.url]) }
    _ = try? await store.flush([folder["pipe.pdf"]])
}

@Test func createsOneFolder() throws {
    let folder = try TestFolder()
    try store.createDirectory(folder["2026"])
    #expect(try store.entry(at: folder["2026"])?.isDirectory == true)
    #expect(throws: FileStoreError.nameTaken) { try store.createDirectory(folder["2026"]) }
    #expect(throws: FileStoreError.notFound) { try store.createDirectory(folder["missing/2026"]) }
}

@Test func comparesVolumes() throws {
    let folder = try TestFolder()
    #expect(try store.sameVolume(folder.url, folder.add("a.pdf")))
    #expect(try !store.sameVolume(folder.url, URL(filePath: "/dev")))
    #expect(throws: FileStoreError.notFound) { try store.sameVolume(folder.url, folder["missing"]) }
}

@Test func reportsADownloadThatCannotStart() throws {
    let folder = try TestFolder()
    #expect(throws: FileStoreError.notFound) { try store.requestDownload(folder["missing.pdf"]) }
    // Not in iCloud Drive.
    #expect(throws: FileStoreError.self) { try store.requestDownload(folder.add("a.pdf")) }
}

/// Only its names are needed, and nobody knows how much iCloud loads if it is asked for a folder. So
/// the system gets no request, which it would refuse here as it does for the file above.
@Test func neverRequestsAWholeFolder() throws {
    let folder = try TestFolder()
    try store.requestDownload(folder.url)
}

/// Loading is allowed for the thread that reads the names, and for no other one.
@Test(.timeLimit(.minutes(1))) func loadsTheNamesInAFolderOnItsOwnThread() async throws {
    let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let (calls, call) = AsyncStream.makeStream(of: (path: String, policy: Int32).self)
    let (released, release) = AsyncStream.makeStream(of: Void.self), isReleased = DispatchSemaphore(value: 0)
    let loader = FolderLoader { path in
        call.yield((path, getiopolicy_np(type, IOPOL_SCOPE_THREAD)))
        isReleased.wait()
        release.yield()
    }
    let before = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
    // The same folder waits only once, however often a search asks for it.
    for _ in 1...3 { loader.load("/a") }
    var seen = calls.makeAsyncIterator(), done = released.makeAsyncIterator()
    let first = try #require(await seen.next())
    #expect(first.path == "/a" && first.policy == IOPOL_MATERIALIZE_DATALESS_FILES_ON)
    isReleased.signal()
    await done.next()
    loader.load("/b")
    #expect(await seen.next()?.path == "/b")
    isReleased.signal()
    #expect(getiopolicy_np(type, IOPOL_SCOPE_THREAD) == before)
}
