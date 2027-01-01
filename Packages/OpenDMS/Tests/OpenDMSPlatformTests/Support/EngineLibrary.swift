import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// What the letters in the tests say. The checks find nothing wrong with `letterAnswer`.
func letter(_ number: Int = 1) -> String {
    "Musterhaus Versicherung AG, Köln, 14. März 2026, Beitragsrechnung für 2025 zu Ihrem Vertrag Nummer \(1000 + number)"
}
let letterName = "2026-03-14 Musterhaus Versicherung AG – Beitragsrechnung.pdf"

func letterAnswer(
    sender: String = "Musterhaus Versicherung AG", date: String = "2026-03-14", year: String = "2025", folder: String = "A"
) -> ClassificationAnswer {
    ClassificationAnswer(
        documentType: "Rechnung", sender: sender, date: date, referenceYear: year, title: "Beitragsrechnung", tags: ["Beitrag"],
        folder: folder, suggestedFolder: "")
}

/// Takes the content of a file for its text. The files in these tests are no real documents.
final class PlainTextRecognizer: TextRecognizer {
    private let before: @Sendable (_ file: URL, _ number: Int) async throws -> Void
    private let after: @Sendable () async throws -> Void
    private let isComplete: Bool
    private let pages: Int?
    private let read = Mutex<[String]>([])
    /// The names of the files that it was asked for.
    var names: [String] { read.withLock { $0 } }

    /// - Parameter before: Gets the number of the call, counted from 1.
    init(
        isComplete: Bool = true, pages: Int? = nil, before: @escaping @Sendable (URL, Int) async throws -> Void = { _, _ in },
        after: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.after = after
        self.isComplete = isComplete
        self.pages = pages
        self.before = before
    }

    func pageCount(of file: URL) async throws -> Int? { pages }
    func recognize(_ file: URL) async throws -> [PageText] {
        let number = read.withLock { $0.append(file.lastPathComponent); return $0.count }
        try await before(file, number)
        let text = try String(contentsOf: file, encoding: .utf8)
        try await after()
        return [PageText(page: 1, text: text, source: .ocr, isComplete: isComplete)]
    }
}

/// A model that always answers what the test says.
final class ModelStub: DocumentClassifier {
    let descriptor: ModelDescriptor
    private let answer: @Sendable (ClassificationRequest) async throws -> ClassificationAnswer
    private let unloading: @Sendable () -> Void
    private let problem = Mutex<ClassifierProblem?>(nil)
    private let state = Mutex((requests: [ClassificationRequest](), checks: 0, unloads: 0))
    var requests: [ClassificationRequest] { state.withLock { $0.requests } }
    var checks: Int { state.withLock { $0.checks } }
    var unloads: Int { state.withLock { $0.unloads } }

    init(
        id: String = "stub",
        _ answer: @escaping @Sendable (ClassificationRequest) async throws -> ClassificationAnswer = { _ in letterAnswer() },
        unloading: @escaping @Sendable () -> Void = {}
    ) {
        descriptor = ModelDescriptor(id: id, displayName: "Stub", contextTokens: 4096)
        self.answer = answer
        self.unloading = unloading
    }

    func setProblem(_ new: ClassifierProblem?) { problem.withLock { $0 = new } }
    func availability() async throws -> ClassifierAvailability {
        state.withLock { $0.checks += 1 }
        return problem.withLock { $0.map { .unavailable($0) } ?? .available }
    }
    func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        state.withLock { $0.requests.append(request) }
        return try await answer(request)
    }
    func unload() async {
        unloading()
        state.withLock { $0.unloads += 1 }
    }
}

/// Every file is a valid document, unless its content says something else.
struct PlainTextProbe: ReadabilityProbe {
    var parse: @Sendable (_ name: String) throws -> Void = { _ in }

    func opens(_ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void) async throws -> Bool {
        let text = try String(contentsOf: url, encoding: .utf8)
        try beforeParsing()
        try parse(url.lastPathComponent)
        return text != "damaged"
    }
}

extension ReadabilityProbe {
    func opens(_ url: URL, as kind: FileKind) async throws -> Bool { try await opens(url, as: kind) {} }
}

/// Triggers a scan when the test says so.
final class ManualWatcher: InboxWatcher {
    private let listeners = Mutex<[UUID: AsyncStream<ScanTrigger>.Continuation]>([:])
    var isWatched: Bool { listeners.withLock { !$0.isEmpty } }

    func triggers() -> AsyncStream<ScanTrigger> {
        AsyncStream(bufferingPolicy: .bufferingOldest(1)) { continuation in
            let id = UUID()
            continuation.yield(.launch)
            continuation.onTermination = { [weak self] _ in self?.listeners.withLock { _ = $0.removeValue(forKey: id) } }
            listeners.withLock { $0[id] = continuation }
        }
    }
    func send(_ trigger: ScanTrigger = .fileEvent) { listeners.withLock { for listener in $0.values { listener.yield(trigger) } } }
}

/// All clocks of the engine. They stand still until the test moves them together.
final class TestTime: Sendable {
    let clock = ManualClock()
    private let wall = Mutex((now: Date(timeIntervalSinceReferenceDate: 820_000_000), uptime: 0.0))  // In December 2026
    var now: Date { wall.withLock { $0.now } }
    var uptime: TimeInterval { wall.withLock { $0.uptime } }

    func advance(by seconds: TimeInterval) {
        wall.withLock { $0.now += seconds; $0.uptime += seconds }
        clock.advance(by: .seconds(seconds))
    }
    /// The Mac sleeps, so nobody works.
    func sleep(for seconds: TimeInterval) {
        wall.withLock { $0.now += seconds }
        clock.advance(by: .seconds(seconds))
    }
    /// Somebody sets the clock on the wall.
    func setBack(by seconds: TimeInterval) { wall.withLock { $0.now -= seconds } }
}

/// A running engine whose time the test moves.
final class EngineScene: Sendable {
    struct Restless: Error {}
    let library: TestLibrary, engine: Engine, time: TestTime
    private let filer: Filer

    init(_ library: TestLibrary, _ parts: EngineParts, _ time: TestTime, priority: TaskPriority = .medium) {
        (self.library, self.time, filer) = (library, time, parts.filer)
        // Its patience is real time. On a busy Mac, a file would have to wait for the next scan.
        engine = Engine(parts, scanner: InboxScanner(parts, patience: .seconds(60)), priority: priority)
    }

    /// Returns when the engine has nothing to do until the time moves or something happens.
    func rest(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        // Long, because all tests share this Mac. What it waits for takes milliseconds.
        let end = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < end {
            // Every alarm sleeps, so none of them is about to ring. One that rings between two questions to
            // the engine would be missed.
            if let alarms = await engine.alarmsAtRest, alarms == time.clock.sleepers { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        let state = await (engine.currentStatus, engine.isResting, engine.numberOfAlarms, time.clock.sleepers)
        Issue.record("The engine does not come to rest: \(state)", sourceLocation: sourceLocation)
        throw Restless()
    }

    func start(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await engine.start()
        try await rest(sourceLocation: sourceLocation)
    }

    func advance(by seconds: TimeInterval, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        time.advance(by: seconds)
        try await rest(sourceLocation: sourceLocation)
    }

    /// A file event, and the 5 seconds in which a new file must not change.
    func look(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await engine.triggered(.fileEvent)
        try await rest(sourceLocation: sourceLocation)
        try await advance(by: 5, sourceLocation: sourceLocation)
    }

    /// The only document whose original name is this.
    func document(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Document {
        let found = try library.store.documents(in: Set(DocumentState.allCases)).filter { $0.originalName == name }
        #expect(found.count == 1, "\(name) has \(found.count) entries", sourceLocation: sourceLocation)
        return try #require(found.first, sourceLocation: sourceLocation)
    }

    var status: EngineStatus { get async { await engine.currentStatus } }
    var runningMove: JournalEntry? { get async { await filer.runningMove } }
}

/// Waits for something that takes milliseconds, also if all tests share the Mac.
func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < end {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("This never happened: \(what)", sourceLocation: sourceLocation)
}

/// Work that waits until a test opens it, and does not care if it is cancelled.
final class Gate: Sendable {
    private let (stream, continuation) = AsyncStream.makeStream(of: Never.self)
    func open() { continuation.finish() }
    func wait() async { await Task { for await _ in stream {} }.value }
}

extension TestLibrary {
    /// The engine is not started yet.
    func scene(
        store: (any Store)? = nil, files: (any FileStore)? = nil, recognizer: any TextRecognizer = PlainTextRecognizer(),
        model: any DocumentClassifier = ModelStub(), time: TestTime = TestTime(),
        lowMemory: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { _ in } },
        conditions: @escaping @Sendable () -> MachineConditions = { MachineConditions(lowPowerMode: false, isHot: false) },
        memory: UInt64 = 16 << 30, log: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        alone: @escaping @Sendable () -> Bool = { true }
    ) -> EngineScene {
        EngineScene(self, parts(
            store: store, files: files, recognizer: recognizer, model: model, time: time, lowMemory: lowMemory,
            conditions: conditions, memory: memory, log: log, alone: alone), time)
    }

    /// - Parameter settings: Also read while the engine works.
    func parts(
        store: (any Store)? = nil, files: (any FileStore)? = nil, recognizer: any TextRecognizer = PlainTextRecognizer(),
        model: any DocumentClassifier = ModelStub(), watcher: any InboxWatcher = ManualWatcher(),
        time: TestTime = TestTime(), lowMemory: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { _ in } },
        conditions: @escaping @Sendable () -> MachineConditions = { MachineConditions(lowPowerMode: false, isHot: false) },
        memory: UInt64 = 16 << 30, fault: @escaping @Sendable (FaultPoint) -> Void = { _ in }, log: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        settings: (@Sendable () -> EngineSettings)? = nil, alone: @escaping @Sendable () -> Bool = { true }
    ) -> EngineParts {
        let store = store ?? self.store, files = files ?? self.files
        return EngineParts(
            store: store, files: files, roots: roots, filer: services(files: files, store: store, fault: fault).filer,
            recognizer: recognizer, classifier: model, probe: PlainTextProbe(), watcher: watcher,
            settings: settings ?? { EngineSettings(filingAlone: alone() ? .on : .off) }, conditions: conditions, lowMemory: lowMemory,
            memory: memory, clock: time.clock, now: { time.now }, uptime: { time.uptime }, log: log)
    }

    func folderService() -> FolderService { FolderService(files: files, store: store, roots: roots, filer: services().filer) }

    /// The user has filed letters of the same sender and type into a folder.
    func confirmLetters(_ count: Int, in folder: Folder? = nil) async throws {
        let folder = folder ?? a
        for number in 0..<count {
            let id = try await addDocument(at: .inbox(name: "confirmed \(number).pdf"))
            var document = try #require(try store.document(id))
            document.metadata = DocumentMetadata(
                documentType: "Rechnung", sender: "Musterhaus Versicherung AG", date: CalendarDate(iso: "2025-03-14"),
                referenceYear: 2024, title: "Beitragsrechnung", tags: [])
            try store.save(document)
            try store.save(Decision(
                documentID: id, folderID: folder.id, metadata: document.metadata!, folderCorrect: true, dateCorrect: true,
                senderCorrect: true, decidedAt: Date()))
            _ = try await services().filer.move(
                id, to: folder.id, subfolder: nil, name: "confirmed \(UUID()).pdf", kind: .filing, trigger: .user)
        }
    }
}
