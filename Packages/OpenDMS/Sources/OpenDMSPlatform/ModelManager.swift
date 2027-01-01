import Foundation
import OpenDMSCore
import Synchronization

public enum ModelManagerError: Error, Equatable, Sendable {
    /// The model works on an answer and does not stop. Nothing was changed. The user can try it again a little
    /// later. If that does not help, only quitting and opening the app again does.
    case stillAnswering
}

/// The model that the user chose, in memory only while there is work.
///
/// Answers, changes of the model and unloading happen one after the other. So a model is
/// never unloaded during an answer, and openDMS never holds two models in memory.
///
/// This is about models that openDMS loads itself. Ollama manages its own memory and is not
/// asked to unload anything, because another program may be using the same model.
///
/// What the caller has to do:
/// - Call `classify` only when no text is being recognized. The model is loaded in there,
///   and together both need several gigabytes. The manager cannot see the recognition.
/// - Call `unload` for every element of `MachineMonitor.lowMemory`.
/// - After low memory, wait some minutes before the next `classify`. It would load the model
///   again at once.
/// - Let the user start a download with `ModelDownloader`. The manager never does. Without
///   the files, a model reports `.notDownloaded`.
///
/// Nobody waits longer than a minute behind a running answer. See `ModelManagerError`, and `classify`
/// for the next document.
///
/// Every problem and error of the chosen model is passed on unchanged.
public actor ModelManager: DocumentClassifier {
    /// How long a model stays in memory after the last document.
    private static let idleTime = Duration.seconds(5 * 60)
    /// How long anybody waits behind an answer.
    private static let patience = Duration.seconds(60)

    private let factory: @Sendable (ModelChoice) throws -> any DocumentClassifier
    private let clock: any Clock<Duration>

    /// Nil until the first successful `select`.
    public private(set) var selected: ModelChoice?
    private var classifier: (any DocumentClassifier)?
    private nonisolated let currentDescriptor = Mutex(
        ModelDescriptor(id: "none", displayName: "", contextTokens: 4096))

    /// Runs from the end of an answer to the start of the next one.
    private var idleTimer: Task<Void, Never>?

    /// Somebody wanted the memory back, but did not wait until the end of the answer.
    private var mustUnload = false
    private var isBusy = false
    private var waiting: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []
    /// For tests.
    var numberWaiting: Int { waiting.count }

    /// - Parameter factory: Makes the classifier for a choice without loading its model. The
    ///   app supplies it, because this package does not know MLX.
    public init(
        factory: @escaping @Sendable (ModelChoice) throws -> any DocumentClassifier,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.factory = factory
        self.clock = clock
    }

    /// Of the model that answers now. It changes with the end of `select`.
    public nonisolated var descriptor: ModelDescriptor { currentDescriptor.withLock { $0 } }

    /// Changes the model. The new one is loaded with the next document.
    ///
    /// Waits for a running answer, but not longer than a minute. To change at once, cancel the task
    /// with the answer first.
    ///
    /// - Throws: The error of the factory, `ModelManagerError`, or `CancellationError`. The old model
    ///   then stays.
    public func select(_ choice: ModelChoice) async throws {
        let new = try factory(choice)
        try await takeTurn(atMost: Self.patience)
        defer { endTurn() }
        guard choice != selected else { return }
        try await freeMemory()
        classifier = new
        selected = choice
        currentDescriptor.withLock { $0 = new.descriptor }
    }

    /// Deletes the files of a model, also those of an unfinished download. Waits for a running
    /// answer and unloads the model first if it is the chosen one. It stays chosen and then
    /// reports `.notDownloaded`.
    ///
    /// - Throws: `DownloadError.alreadyRunning` while the model is downloaded, `ModelManagerError`,
    ///   `CancellationError`, or the error of the disk.
    public func removeFiles(of model: LocalModel, with downloader: ModelDownloader) async throws {
        try await takeTurn(atMost: Self.patience)
        defer { endTurn() }
        if descriptor.id == model.descriptor.id { try await freeMemory() }
        try await downloader.remove(model)
    }

    /// Never loads the model.
    public func availability() async throws -> ClassifierAvailability {
        guard let classifier else { return .unavailable(.notChosen) }
        return try await classifier.availability()
    }

    /// - Throws: `ClassifierError.unavailable(.notReady)` if an earlier answer takes longer than another
    ///   minute. Nothing was asked then, so it is not the fault of the document, and it can be tried again.
    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        do {
            try await takeTurn(atMost: Self.patience)
        } catch ModelManagerError.stillAnswering {
            throw ClassifierError.unavailable(.notReady)
        }
        defer { endTurn() }
        guard let classifier else { throw ClassifierError.unavailable(.notChosen) }
        idleTimer?.cancel()
        let result: Result<ClassificationAnswer, any Error>
        do { result = .success(try await classifier.classify(request)) } catch { result = .failure(error) }
        // Also after an error, because the model may have been loaded before it.
        if mustUnload { try? await freeMemory() } else { startIdleTimer() }
        return try result.get()
    }

    /// Frees the memory at once, or right after the running answer and before all who wait.
    /// The next document loads the model again.
    ///
    /// - Throws: `ModelManagerError` if the answer takes longer than a minute. The memory is freed after it
    ///   all the same.
    public func unload() async throws {
        // In a task of its own, so it also happens if the caller is cancelled.
        try await Task {
            do {
                try await takeTurn(first: true, atMost: Self.patience)
            } catch {
                mustUnload = true
                throw error
            }
            defer { endTurn() }
            try await freeMemory()
        }.value
    }

    // MARK: Memory

    private func startIdleTimer() {
        idleTimer = Task { [weak self, clock] in
            do { try await clock.sleep(for: Self.idleTime) } catch { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        // Whoever is busy either starts the timer again or frees the memory.
        guard !Task.isCancelled, !isBusy else { return }
        isBusy = true
        defer { endTurn() }
        idleTimer = nil  // This task. It must not be cancelled any more.
        try? await freeMemory()
    }

    /// Only for whoever has the turn.
    private func freeMemory() async throws {
        mustUnload = false
        idleTimer?.cancel()
        idleTimer = nil
        try await classifier?.unload()
    }

    // MARK: One after the other

    /// Waits until nobody else works with the model. `endTurn` has to follow.
    ///
    /// - Parameters:
    ///   - first: Goes before all who wait already.
    /// - Throws: `CancellationError`, or `ModelManagerError` after the limit. The caller then has no turn.
    private func takeTurn(first: Bool = false, atMost limit: Duration) async throws {
        try Task.checkCancellation()
        guard isBusy else {
            isBusy = true
            return
        }
        let id = UUID()
        let timer = Task { [clock] in
            do { try await clock.sleep(for: limit) } catch { return }
            leaveLine(id, ModelManagerError.stillAnswering)
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.insert((id, $0), at: first ? 0 : waiting.count) }
        } onCancel: {
            Task { await leaveLine(id, CancellationError()) }
        }
    }

    private func leaveLine(_ id: UUID, _ error: any Error) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).turn.resume(throwing: error)
    }

    private func endTurn() {
        if waiting.isEmpty {
            isBusy = false
        } else {
            waiting.removeFirst().turn.resume()
        }
    }
}
