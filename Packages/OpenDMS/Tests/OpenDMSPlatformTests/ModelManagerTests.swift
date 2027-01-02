import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

private let request = ClassificationRequest(instructions: "", documentText: "", folderNames: [])
private let ollama = ModelChoice.http(url: URL(string: "http://localhost:11434")!, model: "qwen")

/// What happened to all models of a test, in order.
private final class Log: Sendable {
    private let entries = Mutex<[String]>([])
    var all: [String] { entries.withLock { $0 } }
    func add(_ entry: String) { entries.withLock { $0.append(entry) } }
}

/// Loads with the first document, like Qwen. An answer can be held back.
private actor FakeModel: DocumentClassifier {
    nonisolated let descriptor: ModelDescriptor
    private let log: Log
    private let problem: ClassifierProblem?
    private var isLoaded = false
    private var isHeld = false
    private var held: CheckedContinuation<Void, Never>?

    init(_ name: String, log: Log, problem: ClassifierProblem?) {
        descriptor = ModelDescriptor(id: name, displayName: name, contextTokens: 4096)
        self.log = log
        self.problem = problem
    }

    func holdNextAnswer() { isHeld = true }

    func release() {
        held?.resume()
        held = nil
    }

    func availability() -> ClassifierAvailability { problem.map { .unavailable($0) } ?? .available }

    func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        if let problem { throw ClassifierError.unavailable(problem) }
        if !isLoaded { log.add("load \(descriptor.id)") }
        isLoaded = true
        if isHeld {
            isHeld = false
            log.add("think \(descriptor.id)")
            await withCheckedContinuation { held = $0 }
        }
        log.add("answer \(descriptor.id)")
        return ClassificationAnswer(
            documentType: "", sender: descriptor.id, date: "", referenceYear: "", title: "", tags: [], folder: "",
            suggestedFolder: "")
    }

    func unload() {
        isLoaded = false
        log.add("unload \(descriptor.id)")
    }
}

/// A manager with fake models and a clock that the test moves.
private final class Fixture: Sendable {
    struct NoSuchModel: Error {}

    let clock = ManualClock()
    let log: Log
    let small: FakeModel, middle: FakeModel
    let manager: ModelManager

    init(problem: ClassifierProblem? = nil) {
        let log = Log()
        let small = FakeModel("2b", log: log, problem: problem), middle = FakeModel("4b", log: log, problem: problem)
        let server = FakeModel("http", log: log, problem: problem)
        (self.log, self.small, self.middle) = (log, small, middle)
        manager = ModelManager(
            factory: { choice in
                switch choice {
                case .qwen2B: small
                case .qwen4B: middle
                case .http: server
                default: throw NoSuchModel()
                }
            }, clock: clock)
    }

    /// Classifies one document and waits until the time without work is being measured.
    func classifyAndRest() async throws {
        _ = try await manager.classify(request)
        try await until { self.clock.sleepers == 1 }
    }

    /// Starts an answer of the middle model that lasts until `middle.release()`.
    func startLongAnswer() async throws -> Task<ClassificationAnswer, any Error> {
        await middle.holdNextAnswer()
        let answer = Task { [manager] in try await manager.classify(request) }
        try await until { self.log.all.last == "think 4b" }
        return answer
    }

    func until(_ condition: () async -> Bool) async throws {
        while await !condition() { try await Task.sleep(for: .milliseconds(1)) }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ModelManagerTests {
    @Test func unloadsFiveMinutesAfterTheLastDocument() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        try await fixture.classifyAndRest()
        fixture.clock.advance(by: .seconds(200))
        try await fixture.classifyAndRest()

        fixture.clock.advance(by: .seconds(4 * 60 + 59))
        #expect(fixture.clock.sleepers == 1)
        #expect(fixture.log.all == ["load 4b", "answer 4b", "answer 4b"])

        fixture.clock.advance(by: .seconds(1))
        try await fixture.until { fixture.log.all.last == "unload 4b" }

        _ = try await fixture.manager.classify(request)
        #expect(fixture.log.all.suffix(3) == ["unload 4b", "load 4b", "answer 4b"])
    }

    @Test func aLongAnswerIsWork() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        try await fixture.classifyAndRest()
        let answer = try await fixture.startLongAnswer()
        #expect(fixture.clock.sleepers == 0)
        fixture.clock.advance(by: .seconds(600))
        await fixture.middle.release()
        _ = try await answer.value

        try await fixture.until { fixture.clock.sleepers == 1 }
        #expect(!fixture.log.all.contains("unload 4b"))
        fixture.clock.advance(by: .seconds(300))
        try await fixture.until { fixture.log.all.last == "unload 4b" }
    }

    /// The model may be in memory although there was no answer.
    @Test func unloadsAlsoAfterAFailure() async throws {
        let fixture = Fixture(problem: .unreachable)
        try await fixture.manager.select(.qwen4B)
        await #expect(throws: ClassifierError.unavailable(.unreachable)) { try await fixture.manager.classify(request) }
        try await fixture.until { fixture.clock.sleepers == 1 }
        fixture.clock.advance(by: .seconds(300))
        try await fixture.until { fixture.log.all == ["unload 4b"] }
    }

    @Test func unloadsAtOnceWhenAsked() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        try await fixture.classifyAndRest()
        try await fixture.manager.unload()
        #expect(fixture.log.all.last == "unload 4b")
        #expect(fixture.clock.sleepers == 0)
        _ = try await fixture.manager.classify(request)
        #expect(fixture.log.all.suffix(2) == ["load 4b", "answer 4b"])
    }

    @Test func neverUnloadsDuringAnAnswer() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let unloading = Task { try await fixture.manager.unload() }
        try await fixture.until { await fixture.manager.numberWaiting == 1 }
        // Low memory stays a fact, even if nobody waits for the end any more.
        unloading.cancel()
        #expect(fixture.log.all == ["load 4b", "think 4b"])

        await fixture.middle.release()
        #expect(try await answer.value.sender == "4b")
        try await unloading.value
        #expect(fixture.log.all == ["load 4b", "think 4b", "answer 4b", "unload 4b"])
    }

    @Test func lowMemoryGoesBeforeWaitingDocuments() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let next = Task { try await fixture.manager.classify(request) }
        try await fixture.until { await fixture.manager.numberWaiting == 1 }
        let unloading = Task { try await fixture.manager.unload() }
        try await fixture.until { await fixture.manager.numberWaiting == 2 }

        await fixture.middle.release()
        _ = try await (answer.value, next.value)
        try await unloading.value
        #expect(fixture.log.all == ["load 4b", "think 4b", "answer 4b", "unload 4b", "load 4b", "answer 4b"])
    }

    @Test func selectingWaitsForTheAnswerAndUnloadsTheOldModel() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        #expect(fixture.manager.descriptor.id == "4b")
        let answer = try await fixture.startLongAnswer()
        let selecting = Task { try await fixture.manager.select(.qwen2B) }
        try await fixture.until { await fixture.manager.numberWaiting == 1 }
        // A document that comes now must not bring the old model back.
        let next = Task { try await fixture.manager.classify(request) }
        try await fixture.until { await fixture.manager.numberWaiting == 2 }
        #expect(fixture.manager.descriptor.id == "4b")

        await fixture.middle.release()
        #expect(try await answer.value.sender == "4b")
        try await selecting.value
        #expect(try await next.value.sender == "2b")
        #expect(fixture.manager.descriptor.id == "2b")
        #expect(await fixture.manager.selected == .qwen2B)
        #expect(fixture.log.all == ["load 4b", "think 4b", "answer 4b", "unload 4b", "load 2b", "answer 2b"])
    }

    @Test func removesTheFilesOfALoadedModelOnlyAfterUnloading() async throws {
        let fixture = Fixture()
        let root = URL.temporaryDirectory.appending(path: "ModelManagerTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let downloader = ModelDownloader(root: root, session: URLSession(configuration: .ephemeral))
        func model(_ id: String) async throws -> LocalModel {
            let model = LocalModel(
                descriptor: ModelDescriptor(id: id, displayName: id, contextTokens: 4096),
                repository: "test/\(id)", revision: "1", files: [ModelFile(path: "weights", size: 1, sha256: "")])
            let folder = await downloader.directory(for: model)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 1).write(to: folder.appending(path: "weights"))
            return model
        }
        let small = try await model("2b"), middle = try await model("4b")
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let removing = Task {
            try await fixture.manager.removeFiles(of: small, with: downloader)
            #expect(fixture.log.all.last == "answer 4b", "another model stays in memory")
            try await fixture.manager.removeFiles(of: middle, with: downloader)
        }
        try await fixture.until { await fixture.manager.numberWaiting == 1 }
        #expect(await downloader.storedModels(of: [small, middle]).count == 2)

        await fixture.middle.release()
        _ = try await answer.value
        try await removing.value
        #expect(fixture.log.all.last == "unload 4b")
        #expect(await downloader.storedModels(of: [small, middle]).isEmpty)
    }

    @Test func keepsTheOldModelIfTheNewOneCannotBeMade() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        _ = try await fixture.manager.classify(request)
        await #expect(throws: Fixture.NoSuchModel.self) { try await fixture.manager.select(.qwen9B) }
        #expect(await fixture.manager.selected == .qwen4B)
        #expect(try await fixture.manager.classify(request).sender == "4b")
        #expect(!fixture.log.all.contains("unload 4b"))
    }

    @Test func selectingTheSameModelChangesNothing() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        try await fixture.classifyAndRest()
        try await fixture.manager.select(.qwen4B)
        #expect(fixture.log.all == ["load 4b", "answer 4b"])
        #expect(fixture.clock.sleepers == 1)
    }

    @Test func aCancelledDocumentLeavesTheLine() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let next = Task { try await fixture.manager.classify(request) }
        try await fixture.until { await fixture.manager.numberWaiting == 1 }
        next.cancel()
        await #expect(throws: CancellationError.self) { try await next.value }
        await fixture.middle.release()
        _ = try await answer.value
        #expect(fixture.log.all == ["load 4b", "think 4b", "answer 4b"])
        _ = try await fixture.manager.classify(request)
    }

    /// Otherwise the model would stay in memory for good.
    @Test func aCancelledDocumentDoesNotStopTheUnloading() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        try await fixture.classifyAndRest()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.manager.classify(request)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(fixture.clock.sleepers == 1)
    }

    @Test func needsAChoiceFirst() async throws {
        let fixture = Fixture()
        #expect(try await fixture.manager.availability() == .unavailable(.notChosen))
        await #expect(throws: ClassifierError.unavailable(.notChosen)) { try await fixture.manager.classify(request) }
        try await fixture.manager.unload()
        try await fixture.manager.select(.qwen4B)
        #expect(try await fixture.manager.availability() == .available)
        #expect(fixture.log.all.isEmpty, "nothing is loaded before the first document")
    }

    @Test(arguments: [.remoteModel, .modelLocationUnknown, .unreachable, .notDownloaded] as [ClassifierProblem])
    func passesOnProblemsUnchanged(problem: ClassifierProblem) async throws {
        let fixture = Fixture(problem: problem)
        try await fixture.manager.select(ollama)
        #expect(try await fixture.manager.availability() == .unavailable(problem))
        await #expect(throws: ClassifierError.unavailable(problem)) { try await fixture.manager.classify(request) }
    }

    // MARK: An answer that does not end

    /// The settings must not wait for it for ever.
    @Test func givesUpBehindAnAnswerThatDoesNotEnd() async throws {
        let fixture = Fixture(), downloader = ModelDownloader(
            root: .temporaryDirectory.appending(path: "ModelManagerTests-\(UUID().uuidString)"), session: URLSession(configuration: .ephemeral))
        let model = LocalModel(
            descriptor: ModelDescriptor(id: "4b", displayName: "", contextTokens: 4096), repository: "", revision: "", files: [])
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let requests: [@Sendable () async throws -> Void] = [
            { try await fixture.manager.select(.qwen2B) }, { try await fixture.manager.unload() },
            { try await fixture.manager.removeFiles(of: model, with: downloader) },
        ]
        let tasks = requests.map { request in Task { try await request() } }
        try await fixture.until { await fixture.manager.numberWaiting == 3 && fixture.clock.sleepers == 3 }
        fixture.clock.advance(by: .seconds(59))
        #expect(await fixture.manager.numberWaiting == 3)
        fixture.clock.advance(by: .seconds(1))
        for task in tasks { await #expect(throws: ModelManagerError.stillAnswering) { try await task.value } }
        #expect(await fixture.manager.numberWaiting == 0)
        #expect(await fixture.manager.selected == .qwen4B)
        #expect(fixture.log.all == ["load 4b", "think 4b"])

        // Low memory stays a fact.
        await fixture.middle.release()
        #expect(try await answer.value.sender == "4b")
        #expect(fixture.log.all == ["load 4b", "think 4b", "answer 4b", "unload 4b"])
        try await fixture.manager.select(.qwen2B)
        #expect(try await fixture.manager.classify(request).sender == "2b")
        #expect(!fixture.log.all.suffix(3).contains("unload 2b"))
    }

    /// Otherwise the engine would wait for a place forever, and no other document would have its turn.
    @Test func theNextDocumentDoesNotWaitForeverEither() async throws {
        let fixture = Fixture()
        try await fixture.manager.select(.qwen4B)
        let answer = try await fixture.startLongAnswer()
        let next = Task { try await fixture.manager.classify(request) }
        try await fixture.until { await fixture.manager.numberWaiting == 1 && fixture.clock.sleepers == 1 }
        fixture.clock.advance(by: .seconds(59))
        #expect(await fixture.manager.numberWaiting == 1)
        fixture.clock.advance(by: .seconds(1))
        await #expect(throws: ClassifierError.unavailable(.notReady)) { try await next.value }
        #expect(await fixture.manager.numberWaiting == 0)

        // The running answer is not lost, and the next one has its turn again.
        await fixture.middle.release()
        #expect(try await answer.value.sender == "4b")
        #expect(try await fixture.manager.classify(request).sender == "4b")
    }
}
