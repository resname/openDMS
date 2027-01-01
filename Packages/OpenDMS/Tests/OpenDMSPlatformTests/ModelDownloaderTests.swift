import CryptoKit
import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

private let revision = "0123456789abcdef0123456789abcdef01234567"
private let config = Data("{\"model_type\": \"stub\"}".utf8)
private let weights = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

/// A stub server with two files, a model that describes them, and an empty folder.
private final class Fixture {
    let server = StubServer(files: ["config.json": config, "model.safetensors": weights])
    let root = URL.temporaryDirectory.appending(path: "ModelDownloaderTests-\(UUID().uuidString)")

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

@Test func theCatalogNamesPinnedFiles() {
    for model in [ModelCatalog.qwen2B, ModelCatalog.qwen4B, ModelCatalog.qwen9B] {
        #expect(model.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil)
        #expect(model.files.allSatisfy { $0.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil && $0.size > 0 })
        #expect(Set(model.files.map(\.path)).isSuperset(of: ["config.json", "tokenizer.json", "tokenizer_config.json"]))
        #expect(model.files.contains { $0.path.hasSuffix(".safetensors") })
    }
}
