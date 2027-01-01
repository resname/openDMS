import CryptoKit
import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

private let revision = "0123456789abcdef0123456789abcdef01234567"
private let config = Data("{\"model_type\": \"stub\"}".utf8)
private let weights = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

/// A stub server with two files, a model that describes them, and an empty folder.
private final class Fixture {
    let server = StubServer(files: ["config.json": config, "model.safetensors": weights])
    let root: URL

    init(root: URL = .temporaryDirectory.appending(path: "ModelDownloaderTests-\(UUID().uuidString)")) {
        self.root = root
    }

    var model: LocalModel {
        func file(_ path: String, _ data: Data) -> ModelFile {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return ModelFile(path: path, size: Int64(data.count), sha256: digest)
        }
        return LocalModel(
            descriptor: ModelDescriptor(id: "stub", displayName: "Stub", contextTokens: 4096),
            repository: server.repository, revision: revision,
            files: [file("config.json", config), file("model.safetensors", weights)])
    }

    func downloader(freeSpace: Int64 = .max) -> ModelDownloader {
        ModelDownloader(root: root, session: server.session, freeDiskSpace: { _ in freeSpace })
    }

    /// Loads the first file and 40,000 bytes of the second, then loses the connection.
    func interruptedDownload() async throws {
        server.set(.stall(after: 40_000), for: "model.safetensors")
        let share = Double(config.count + 40_000) / Double(config.count + weights.count)
        _ = try await downloader().download(model) { [server] in
            if $0 >= share { server.breakConnection() }
        }
    }

    func placePartialWeights(_ data: Data) async throws {
        let directory = await downloader().directory(for: model)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appending(path: "model.safetensors.partial"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Test func placesCompleteFiles() async throws {
    let fixture = Fixture()
    let downloader = fixture.downloader()
    let progress = Mutex<[Double]>([])
    #expect(await !downloader.isComplete(fixture.model))

    let directory = try await downloader.download(fixture.model) { value in progress.withLock { $0.append(value) } }

    #expect(await directory == downloader.directory(for: fixture.model))
    #expect(try Data(contentsOf: directory.appending(path: "config.json")) == config)
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).count == 2)
    #expect(await downloader.isComplete(fixture.model))
    let values = progress.withLock { $0 }
    #expect(values == values.sorted())
    #expect(values.last == 1)
}

@Test func asksHuggingFaceForThePinnedRevision() async throws {
    let fixture = Fixture()
    _ = try await fixture.downloader().download(fixture.model) { _ in }
    let urls = fixture.server.requests.compactMap { $0.url?.absoluteString }
    #expect(urls.count == 2)
    #expect(urls.allSatisfy { $0.hasPrefix("https://huggingface.co/") && $0.contains(revision) })
}

@Test func doesNotLoadACompleteModelAgain() async throws {
    let fixture = Fixture()
    _ = try await fixture.downloader().download(fixture.model) { _ in }
    _ = try await fixture.downloader(freeSpace: 0).download(fixture.model) { _ in }
    #expect(fixture.server.requests.count == 2)
}

@Test func refusesAFileWithOneChangedByte() async throws {
    let fixture = Fixture()
    var changed = weights
    changed[50_000] ^= 1
    fixture.server.replace("model.safetensors", with: changed)
    let downloader = fixture.downloader()

    await #expect(throws: DownloadError.checksumMismatch("model.safetensors")) {
        try await downloader.download(fixture.model) { _ in }
    }
    #expect(await !downloader.isComplete(fixture.model))

    // The bad bytes are gone, so the next attempt starts over and succeeds.
    fixture.server.replace("model.safetensors", with: weights)
    _ = try await downloader.download(fixture.model) { _ in }
    #expect(await downloader.isComplete(fixture.model))
}

@Test func continuesAnInterruptedDownload() async throws {
    let fixture = Fixture()
    await #expect(throws: URLError.self) { try await fixture.interruptedDownload() }
    #expect(await !fixture.downloader().isComplete(fixture.model))

    // A new downloader stands for the next launch of the app.
    let directory = try await fixture.downloader().download(fixture.model) { _ in }

    #expect(fixture.server.requests.count == 3, "config.json is not loaded twice")
    #expect(fixture.server.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=40000-")
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
    #expect(await fixture.downloader().isComplete(fixture.model))
}

@Test func startsOverIfTheServerSendsTheWholeFile() async throws {
    let fixture = Fixture()
    try? await fixture.interruptedDownload()
    fixture.server.set(.ignoresRanges, for: "model.safetensors")
    let directory = try await fixture.downloader().download(fixture.model) { _ in }
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

/// For example the page of a hotel network that wants a login.
@Test func aWrongAnswerDoesNotCostTheProgress() async throws {
    let fixture = Fixture()
    try? await fixture.interruptedDownload()
    fixture.server.set(.page(Data("<html>Welcome</html>".utf8)), for: "model.safetensors")
    await #expect(throws: URLError(.badServerResponse)) {
        try await fixture.downloader().download(fixture.model) { _ in }
    }

    fixture.server.set(.normal, for: "model.safetensors")
    let directory = try await fixture.downloader().download(fixture.model) { _ in }
    #expect(fixture.server.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=40000-")
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

@Test(.timeLimit(.minutes(1))) func stopsAtTheExpectedSize() async throws {
    let fixture = Fixture()
    fixture.server.set(.endless(Data(count: weights.count + 1)), for: "model.safetensors")
    await #expect(throws: DownloadError.checksumMismatch("model.safetensors")) {
        try await fixture.downloader().download(fixture.model) { #expect($0 <= 1) }
    }
    // What comes after the right bytes does no harm.
    fixture.server.set(.endless(weights + Data(count: 1)), for: "model.safetensors")
    let directory = try await fixture.downloader().download(fixture.model) { #expect($0 <= 1) }
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

@Test(.timeLimit(.minutes(1))) func keepsThePartialFileWhenTheDiskFillsUp() async throws {
    let volume = try SmallVolume()
    defer { volume.eject() }
    let fixture = Fixture(root: volume.url.appending(path: "Models"))
    try await fixture.placePartialWeights(weights.prefix(40_000))
    try volume.fill(leaving: 20_000)

    let error = await #expect(throws: DownloadError.self) {
        // There was enough space at the start. Something else used it up meanwhile.
        try await fixture.downloader().download(fixture.model) { _ in }
    }
    guard case .notEnoughDiskSpace(let needed) = error else {
        Issue.record("\(String(describing: error))")
        return
    }
    #expect(needed > 0 && needed < 73_000, "counts only what is still missing")

    try volume.makeRoom()
    let directory = try await fixture.downloader().download(fixture.model) { _ in }
    let range = try #require(fixture.server.requests.last?.value(forHTTPHeaderField: "Range"))
    #expect(range.hasPrefix("bytes=") && range != "bytes=0-")
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

@Test func checksTheDiskSpaceBeforeTheFirstRequest() async throws {
    let fixture = Fixture()
    let needed = Int64((Double(config.count + weights.count) * 1.2).rounded(.up))
    await #expect(throws: DownloadError.notEnoughDiskSpace(needed: needed)) {
        try await fixture.downloader(freeSpace: needed - 1).download(fixture.model) { _ in }
    }
    #expect(fixture.server.requests.isEmpty)
    _ = try await fixture.downloader(freeSpace: needed).download(fixture.model) { _ in }
}

@Test func countsOnlyMissingBytesAsNeededSpace() async throws {
    let fixture = Fixture()
    try? await fixture.interruptedDownload()
    await #expect(throws: DownloadError.notEnoughDiskSpace(needed: 72_000)) {
        try await fixture.downloader(freeSpace: 71_999).download(fixture.model) { _ in }
    }
    _ = try await fixture.downloader(freeSpace: 72_000).download(fixture.model) { _ in }
}

@Test func reportsAnHTTPError() async throws {
    let fixture = Fixture()
    fixture.server.set(.status(404), for: "model.safetensors")
    await #expect(throws: DownloadError.http(404)) {
        try await fixture.downloader().download(fixture.model) { _ in }
    }
    #expect(await !fixture.downloader().isComplete(fixture.model))
}

@Test func aShortenedFileIsNotComplete() async throws {
    let fixture = Fixture()
    let directory = try await fixture.downloader().download(fixture.model) { _ in }
    let handle = try FileHandle(forWritingTo: directory.appending(path: "model.safetensors"))
    try handle.truncate(atOffset: 10)
    try handle.close()
    #expect(await !fixture.downloader().isComplete(fixture.model))
    _ = try await fixture.downloader().download(fixture.model) { _ in }
    #expect(await fixture.downloader().isComplete(fixture.model))
}

@Test(.timeLimit(.minutes(1))) func stopsWhenCancelledAndKeepsWhatItHas() async throws {
    let fixture = Fixture()
    fixture.server.set(.stall(after: 40_000), for: "model.safetensors")
    let (arrived, continuation) = AsyncStream<Void>.makeStream()
    let model = fixture.model
    let downloader = fixture.downloader()
    let task = Task {
        try await downloader.download(model) { if $0 > 0.3 { continuation.yield() } }
    }
    for await _ in arrived { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }

    fixture.server.set(.normal, for: "model.safetensors")
    _ = try await downloader.download(model) { _ in }
    #expect(fixture.server.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=40000-")
}

@Test(.timeLimit(.minutes(1))) func refusesASecondDownloadOfTheSameModel() async throws {
    let fixture = Fixture(), other = Fixture()
    fixture.server.set(.stall(after: 40_000), for: "model.safetensors")
    let (arrived, continuation) = AsyncStream<Void>.makeStream()
    let model = fixture.model
    let downloader = fixture.downloader()
    let first = Task {
        try await downloader.download(model) { if $0 > 0.3 { continuation.yield() } }
    }
    for await _ in arrived { break }

    await #expect(throws: DownloadError.alreadyRunning) { try await downloader.download(model) { _ in } }
    // Another downloader stands for another process with the same folder.
    await #expect(throws: DownloadError.alreadyRunning) { try await fixture.downloader().download(model) { _ in } }
    _ = try await downloader.download(other.model) { _ in }
    #expect(fixture.server.requests.count == 2)

    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    fixture.server.set(.normal, for: "model.safetensors")
    let directory = try await fixture.downloader().download(model) { _ in }
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

@Test func finishesAFileThatOnlyLacksItsName() async throws {
    let fixture = Fixture()
    try await fixture.placePartialWeights(weights)
    let directory = try await fixture.downloader().download(fixture.model) { _ in }
    #expect(fixture.server.requests.compactMap { $0.url?.lastPathComponent } == ["config.json"])
    #expect(try Data(contentsOf: directory.appending(path: "model.safetensors")) == weights)
}

/// A power failure can leave a partial file with the right length and without its content.
@Test func throwsAwayADamagedPartialFile() async throws {
    let fixture = Fixture()
    try await fixture.placePartialWeights(Data(count: 40_000))
    await #expect(throws: DownloadError.checksumMismatch("model.safetensors")) {
        try await fixture.downloader().download(fixture.model) { _ in }
    }
    #expect(await !fixture.downloader().isComplete(fixture.model))
    _ = try await fixture.downloader().download(fixture.model) { _ in }
    #expect(fixture.server.requests.last?.value(forHTTPHeaderField: "Range") == nil)
    #expect(await fixture.downloader().isComplete(fixture.model))
}

@Test func usesTheSimpleNumberIfTheVolumeCannotSayWhatItCouldFree() throws {
    #expect(ModelDownloader.freeSpace(withPurgeable: 7, withoutPurgeable: 5) == 7)
    #expect(ModelDownloader.freeSpace(withPurgeable: nil, withoutPurgeable: 5) == 5)
    // Some volumes report 0 instead of nothing.
    #expect(ModelDownloader.freeSpace(withPurgeable: 0, withoutPurgeable: 5) == 5)
    #expect(ModelDownloader.freeSpace(withPurgeable: nil, withoutPurgeable: nil) == 0)
    #expect(try ModelDownloader.freeSpace(at: .temporaryDirectory) > 0)
}

@Test func listsAndRemovesOneModel() async throws {
    let fixture = Fixture(), other = Fixture(root: fixture.root)
    let downloader = fixture.downloader(), catalog = [fixture.model, other.model]
    #expect(await downloader.storedModels(of: catalog).isEmpty)
    let directory = try await downloader.download(fixture.model) { _ in }
    try await other.placePartialWeights(Data(count: 40_000))
    let foreign = directory.appending(path: "notes.txt")
    try Data("not from the catalog".utf8).write(to: foreign)

    let stored = await downloader.storedModels(of: catalog)
    #expect(stored.map(\.model.repository) == [fixture.model.repository, other.model.repository])
    #expect(stored.map(\.size) == [Int64(config.count + weights.count), 40_000])
    #expect(stored.map(\.isComplete) == [true, false])

    try await downloader.remove(other.model)
    #expect(await downloader.storedModels(of: catalog).map(\.isComplete) == [true])
    try await downloader.remove(fixture.model)
    #expect(await downloader.storedModels(of: catalog).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()) == ["notes.txt"])
    try await downloader.remove(fixture.model)  // Nothing is left, and that is fine.
    _ = try await downloader.download(fixture.model) { _ in }
}

@Test func neverRemovesThroughASymbolicLink() async throws {
    let fixture = Fixture(), elsewhere = Fixture()
    defer { withExtendedLifetime(elsewhere) {} }
    let target = try await elsewhere.downloader().download(elsewhere.model) { _ in }
    let directory = await fixture.downloader().directory(for: fixture.model)
    let files = FileManager.default

    // The folder of the model is a link, and after that the folder above it.
    for (link, destination) in [
        (directory, target), (directory.deletingLastPathComponent(), target.deletingLastPathComponent()),
    ] {
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(
            atPath: link.path(percentEncoded: false).trimmingSuffix("/"),
            withDestinationPath: destination.path(percentEncoded: false))
        #expect(await fixture.downloader().storedModels(of: [fixture.model]).isEmpty)
        await #expect(throws: POSIXError.self) { try await fixture.downloader().remove(fixture.model) }
        try files.removeItem(at: fixture.root)
    }

    // A file is a link. Only the link goes.
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    try files.createSymbolicLink(
        at: directory.appending(path: "model.safetensors"), withDestinationURL: target.appending(path: "model.safetensors"))
    try await fixture.downloader().remove(fixture.model)
    #expect(try files.contentsOfDirectory(atPath: directory.path()).isEmpty)
    #expect(await elsewhere.downloader().isComplete(elsewhere.model))
}

@Test(.timeLimit(.minutes(1))) func doesNotRemoveWhatIsBeingDownloaded() async throws {
    let fixture = Fixture()
    fixture.server.set(.stall(after: 40_000), for: "model.safetensors")
    let (arrived, continuation) = AsyncStream<Void>.makeStream()
    let model = fixture.model, downloader = fixture.downloader()
    let download = Task { try await downloader.download(model) { if $0 > 0.3 { continuation.yield() } } }
    for await _ in arrived { break }
    await #expect(throws: DownloadError.alreadyRunning) { try await downloader.remove(model) }
    #expect(await downloader.storedModels(of: [model]).map(\.size) == [Int64(config.count + 40_000)])

    download.cancel()
    _ = try? await download.value
    try await downloader.remove(model)
    #expect(await downloader.storedModels(of: [model]).isEmpty)
}

@Test func theCatalogNamesPinnedFiles() {
    #expect(ModelCatalog.all.count == 3)
    for model in ModelCatalog.all {
        // `remove` relies on this: a path could lead out of the folder of the model.
        #expect(model.files.allSatisfy { !$0.path.contains("/") && !$0.path.hasPrefix(".") && !$0.path.isEmpty })
        #expect(model.repository.wholeMatch(of: /[\w-]+\/[\w-][\w.-]*/) != nil)
        #expect(model.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil)
        #expect(model.files.allSatisfy { $0.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil && $0.size > 0 })
        #expect(Set(model.files.map(\.path)).isSuperset(of: ["config.json", "tokenizer.json", "tokenizer_config.json"]))
        #expect(model.files.contains { $0.path.hasSuffix(".safetensors") })
    }
}
