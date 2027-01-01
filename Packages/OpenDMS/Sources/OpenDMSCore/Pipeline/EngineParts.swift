import Foundation

/// What the user has decided about the work of the engine.
public struct EngineSettings: Codable, Equatable, Sendable {
    /// Only documents for which there is no reason to ask, see `Analysis.reasonsToAsk`.
    public var fileAutomatically = false

    public init(fileAutomatically: Bool = false) { self.fileAutomatically = fileAutomatically }
}

/// Everything that the engine works with.
public struct EngineParts: Sendable {
    public var store: any Store
    public var files: any FileStore
    public var roots: Roots
    /// The only one for this library. Whatever else moves something in it uses the same.
    public var filer: Filer
    public var recognizer: any TextRecognizer
    public var classifier: any DocumentClassifier
    public var probe: any ReadabilityProbe
    public var watcher: any InboxWatcher
    public var settings: @Sendable () -> EngineSettings
    public var conditions: @Sendable () -> MachineConditions
    /// An element each time the Mac has too little memory, see `MachineMonitor.lowMemory`.
    public var lowMemory: @Sendable () -> AsyncStream<Void>
    /// Measures every pause. Nobody can set it, and it goes on while the Mac sleeps.
    public var clock: any Clock<Duration>
    /// The clock on the wall.
    public var now: @Sendable () -> Date
    /// See `InboxScanner`. Goes along with `now`.
    public var uptime: @Sendable () -> TimeInterval
    public var log: @Sendable (EngineEvent) -> Void

    public init(
        store: any Store, files: any FileStore, roots: Roots, filer: Filer, recognizer: any TextRecognizer,
        classifier: any DocumentClassifier, probe: any ReadabilityProbe, watcher: any InboxWatcher,
        settings: @escaping @Sendable () -> EngineSettings, conditions: @escaping @Sendable () -> MachineConditions,
        lowMemory: @escaping @Sendable () -> AsyncStream<Void>, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        log: @escaping @Sendable (EngineEvent) -> Void = { _ in }
    ) {
        self.store = store
        self.files = files
        self.roots = roots
        self.filer = filer
        self.recognizer = recognizer
        self.classifier = classifier
        self.probe = probe
        self.watcher = watcher
        self.settings = settings
        self.conditions = conditions
        self.lowMemory = lowMemory
        self.clock = clock
        self.now = now
        self.uptime = uptime
        self.log = log
    }
}

/// Something for the log. Has IDs, states and numbers only, so nothing from a document or its name
/// can get there.
public enum EngineEvent: Equatable, Sendable {
    case started, stopped
    case recovered(outcomes: Int, open: Int)
    case processed(DocumentID, DocumentProcessor.Outcome)
    case paused(EngineStatus)
    /// See `String(describingWithoutContent:)`.
    case failed(String)
}

extension String {
    /// The kind of an error and its number. The error itself can contain text of a document, a name or
    /// a path.
    init(describingWithoutContent error: any Error) {
        let error = error as NSError
        self = "\(error.domain) \(error.code)"
    }
}
