import Foundation

/// Connects all parts: watches the inbox, processes one document after the other, and settles what was
/// interrupted. The only entry point that the app needs for this work.
///
/// Everything that can wait has an alarm, so nothing depends on an event that can be missed. For
/// another inbox or library, stop this engine and make a new one with new parts.
public actor Engine {
    private let parts: EngineParts
    private let priority: TaskPriority
    private let processor: DocumentProcessor
    private let scanner: InboxScanner
    private let waitingList: WaitingList
    private let statusBroadcast = Broadcast<EngineStatus>(startingWith: .idle)
    private let changesBroadcast = Broadcast<Void>()

    private var classifier: any DocumentClassifier
    /// Grows with each other object, so that an old call is not taken for one of this model.
    private var modelNumber = 0
    private var intake: Intake
    private var findings = Intake.Findings()
    private var upkeep: Upkeep
    private var isWaitingForMainFolders = false

    /// What the app has asked for last.
    private(set) var wantsToRun = false
    private var loop: Task<Void, Never>?
    private var listeners: [Task<Void, Never>] = []
    private var work: Task<DocumentProcessor.Outcome, any Error>?
    /// What `work` is about, as soon as its attempt is counted.
    private var attempt: (id: DocumentID, number: Int)?
    /// Work that took too long and ignores that it was cancelled.
    private var neverEnding: Set<DocumentID> = []
    /// The call to the model that does not end, and its document. Until it does, nothing is asked of this
    /// model, not even to free its memory, because that would wait for the same call. MLX and a server end
    /// when they are cancelled, so this is the last resort: only a new start of the app helps.
    private var stuckCall: (id: UUID, document: DocumentID)?
    private var alarms: Alarms
    private var news: CheckedContinuation<Void, Never>?
    private var hasNews = false
    /// The uptime.
    private var lastLowMemory: TimeInterval?
    private var memoryIsBack: AsyncStream<Never>.Continuation?

    private var mustRecover = false, mustCheckFolders = false, mustScan = false, mustCompare = false
    /// Since the last comparison, nobody has looked at all documents without a text.
    private var mustReadTexts = false
    private var lastText: DocumentID?
    /// The file of the library whose text is being read.
    private let openedText = Locked<FileEntry?>(nil)
    /// The last step was a scan.
    private var hasScanned = false
    private var userAskedNow = false
    private var modelProblem: ClassifierProblem?
    /// How often something failed in a row.
    private var failures: [Alarms.Name: Int] = [:]
    /// Documents that wait for their next attempt.
    private var failed: Set<DocumentID> = []
    private(set) var currentStatus = EngineStatus.idle

    public init(_ parts: EngineParts) {
        self.init(parts, scanner: InboxScanner(parts))
    }

    /// - Parameter priority: Of all work. Only tests use another one than `utility`: they share the
    ///   threads with hundreds of other tests, which would all go first.
    init(_ parts: EngineParts, scanner: InboxScanner, priority: TaskPriority = .utility) {
        self.parts = parts
        self.priority = priority
        classifier = parts.classifier
        upkeep = Upkeep(parts)
        processor = DocumentProcessor(parts, folders: upkeep.folders)
        self.scanner = scanner
        waitingList = WaitingList(store: parts.store)
        intake = Intake(parts)
        alarms = Alarms(clock: parts.clock, priority: priority)
    }

    // MARK: For the app

    /// The status now and after each change. Every use gives a stream of its own.
    public nonisolated var status: AsyncStream<EngineStatus> { statusBroadcast.stream() }

    /// An element each time something in the store or in `notices` can have changed. Every use gives a
    /// stream of its own.
    public nonisolated var changes: AsyncStream<Void> { changesBroadcast.stream() }

    /// Settles interrupted moves, looks for the folders, and then scans the inbox. Returns at once. Does
    /// nothing if it runs already. While `stop` still waits, it begins after that.
    public func start() {
        wantsToRun = true
        if loop == nil { begin() }
    }

    private func begin() {
        // Nothing may happen unnoticed between the first scan and the first event.
        let triggers = parts.watcher.triggers(), lowMemory = parts.lowMemory()
        listeners = [
            Task(priority: priority) { [weak self] in
                // The engine scans at its start anyway.
                for await trigger in triggers where trigger != .launch { await self?.triggered(trigger) }
            },
            Task(priority: priority) { [weak self] in
                for await _ in lowMemory { await self?.memoryIsLow() }
            },
        ]
        beginAnew()
        parts.log(.started)
        loop = Task(priority: priority) { await run() }
    }

    /// Returns when nothing runs anymore. The document that was being processed stays `pending`.
    ///
    /// A move that has begun is finished first. It can wait without a limit for another app, so do not
    /// wait for this when the app ends: `Recovery` settles what is left.
    public func stop() async {
        wantsToRun = false
        guard let loop else { return }
        loop.cancel()
        work?.cancel()
        // At once: the app can end before the work does, and then it would look as if the document had
        // ended the app.
        if let attempt { try? parts.store.setAttempts(attempt.number - 1, for: attempt.id) }
        if let file = openedText.withLock({ $0 }) { try? parts.store.forgetOpenings(of: file) }
        wakeUp()
        await loop.value
    }

    /// Looks at once and tries everything again, also with low power or a hot Mac until all documents are
    /// done.
    public func processNow() {
        alarms.cancelAll { ![.memory, .move].contains($0) }
        failures = [:]
        modelProblem = nil
        userAskedNow = true
        beginAnew()
        wakeUp()
    }

    /// To be called after the user has settled something in the store, such as a folder or a document that
    /// has to be read again. Looks for the folders and into the inbox at once. Unlike `processNow`, it
    /// ends no pause, except that of a failed document whose attempts somebody has set back to 0.
    ///
    /// - Parameter error: If the decision or the undo has failed. After `FilingError.fileOfAnotherDocument`,
    ///   this also compares the library, and then the user can try it again. It does so as well after one of the
    ///   `uncheckedDocuments` has changed.
    public func storeChanged(after error: (any Error)? = nil) {
        for id in failed where (try? parts.store.attempts(for: id)) == 0 {
            failed.remove(id)
            alarms.cancel(.document(id))
        }
        (mustCheckFolders, mustScan) = (true, true)
        let count = unchecked.count
        unchecked.removeAll { old in (try? parts.store.document(old.id)).map { $0 != old } ?? false }
        if unchecked.count < count || error as? FilingError == .fileOfAnotherDocument { mustCompare = true }
        wakeUp()
    }

    /// Uses this model from now on. To be called as well when the same one can work again, for example
    /// after its download. An answer that is not finished does not count. A call that never ends still blocks
    /// the same object, and another one works at once.
    public func setClassifier(_ classifier: any DocumentClassifier) {
        if classifier as AnyObject !== self.classifier as AnyObject {
            modelNumber += 1
            stuckCall = nil
        }
        self.classifier = classifier
        alarms.cancel(.model)
        failures[.model] = nil
        modelProblem = nil
        work?.cancel()
        wakeUp()
    }

    /// Everything that the user has to know or decide now. Ask again after each element of `changes`.
    public func notices() async throws -> [Notice] {
        // One is enough, because the same helps for all.
        let stuck = stuckCall.map { [$0.document] } ?? Array(neverEnding)
        let notices = try await stuck.map { .workNeverEnds($0) } + upkeep.notices(findings)
        return isWaitingForMainFolders ? [.waitingForMainFolders] + notices : notices
    }

    /// The user has read `Notice.moveNotDone` or `notFoundAfterMove`. All others disappear only when
    /// they are settled.
    public func dismiss(_ move: JournalID) throws {
        try parts.store.forgetMoves([move])
        changesBroadcast.send(())
    }

    /// Filed documents of which the last comparison with the library could not say where their file is, or
    /// whether it still has the same content. The next one looks again.
    public var uncheckedDocuments: [DocumentID] { unchecked.map(\.id) }
    /// As they were then.
    private var unchecked: [Document] = []

    // MARK: Events

    func triggered(_ trigger: ScanTrigger) {
        mustScan = true
        // While the Mac slept, iCloud can have brought new names.
        if trigger == .wake || trigger == .user { mustCheckFolders = true }
        wakeUp()
    }

    /// The pause comes first. Otherwise the model would be loaded again at once.
    private func memoryIsLow() async {
        lastLowMemory = parts.uptime()
        setAlarm(.memory, .seconds(5 * 60))
        // It waits for a running answer. If that is not soon over, the time limit of the answer helps.
        if stuckCall == nil { try? await freeMemory() }
    }

    private func freeMemory() async throws {
        let limit = TimeLimit(clock: parts.clock, uptime: parts.uptime, patience: 0)
        try await limit.run(60) { [classifier] in try await classifier.unload() }
    }

    /// True while nothing happens until an alarm rings or something else calls `wakeUp`.
    var isResting: Bool { news != nil || loop == nil }
    /// The number of alarms if it rests, in one step.
    var alarmsAtRest: Int? { isResting ? alarms.count : nil }
    var isStopping: Bool { loop?.isCancelled == true }
    var numberOfAlarms: Int { alarms.count }

    private func wakeUp() {
        hasNews = true
        news?.resume()
        news = nil
    }

    private func waitForNews() async {
        if !hasNews { await withCheckedContinuation { news = $0 } }
        hasNews = false
    }

    private func beginAnew() { (mustRecover, mustCheckFolders, mustScan, mustCompare) = (true, true, true, true) }

    private func setAlarm(_ name: Alarms.Name, _ pause: Duration) {
        alarms.set(name, after: pause) { [weak self] in await self?.ring($0, $1) }
    }

    /// After a failure. The pauses grow until the same thing works again.
    private func setRetry(_ name: Alarms.Name, atMost longest: Duration = .seconds(60 * 60)) {
        failures[name, default: 0] += 1
        setAlarm(name, min(RetrySchedule.delay(afterFailures: failures[name] ?? 1), longest))
    }

    private func ring(_ name: Alarms.Name, _ number: Int) {
        guard alarms.hasRung(name, number) else { return }
        switch name {
        // The file can be another one by now.
        case .scan, .document: mustScan = true
        case .recovery: mustRecover = true
        case .folders: mustCheckFolders = true
        // The folders first. Otherwise documents in a folder with another name would seem to have moved.
        case .comparison: (mustCheckFolders, mustCompare) = (true, true)
        case .pause: beginAnew()
        case .memory: memoryIsBack?.finish()
        case .model, .conditions: break
        case .move:
            // Perhaps there is a new notice, see `Notices.patience`.
            changesBroadcast.send(())
            return setAlarm(.move, .seconds(Notices.patience))
        }
        wakeUp()
    }

    // MARK: The loop

    private func run() async {
        while !Task.isCancelled {
            do {
                if !alarms.isSet(.pause), try await doNextStep() {
                    changesBroadcast.send(())
                    continue
                }
            } catch is CancellationError {
                continue  // Another model, or the end.
            } catch {
                guard pause(after: error) else { break }
            }
            changesBroadcast.send(())
            await waitForNews()
        }
        alarms.cancelAll()
        for listener in listeners { listener.cancel() }
        if currentStatus != .databaseDamaged { show(.idle) }
        loop = nil
        parts.log(.stopped)
        if wantsToRun { begin() }
    }

    /// - Returns: False if there is nothing to do now.
    private func doNextStep() async throws -> Bool {
        setAlarm(.move, .seconds(Notices.patience))
        defer { alarms.cancel(.move) }
        if mustRecover {
            mustRecover = false
            try await recover()
        } else if mustCheckFolders {
            mustCheckFolders = false
            try await checkFolders()
        } else if mustScan, !hasScanned {
            (mustScan, hasScanned) = (false, true)
            try await scan()
        } else if mustCompare {
            // After the scan: a file that is in the inbox now belongs to nobody in the library.
            mustCompare = false
            try await compare()
        } else {
            // After each scan, a document has its turn, also if something happens in the inbox all the time.
            hasScanned = false
            if let document = try nextDocument() {
                try await process(document)
            } else if !mustRecover, !mustScan {
                return try await readText()
            }
        }
        return true
    }

    /// Something is wrong that concerns everything, so everything waits.
    ///
    /// - Returns: False if the engine cannot go on.
    private func pause(after error: any Error) -> Bool {
        parts.log(.failed(String(describingWithoutContent: error)))
        switch error {
        case FilingError.store(let error): return pause(after: error)
        case FileStoreError.notLocal:
            for folder in [parts.roots.library, parts.roots.inbox] {
                // If iCloud refuses, the next attempt asks again.
                if let missing = try? parts.files.placeholder(onTheWayTo: folder) { try? parts.files.requestDownload(missing) }
            }
            isWaitingForMainFolders = true
            show(.idle)
            setAlarm(.pause, .seconds(60))
        case is FileStoreError:
            isWaitingForMainFolders = false
            show(.accessLost)
            setAlarm(.pause, .seconds(60))
        case StoreError.damaged:
            show(.databaseDamaged)
            wantsToRun = false
            return false
        default:
            show(error as? StoreError == .noSpace ? .diskFull : .databaseUnavailable)
            setRetry(.pause)
        }
        return true
    }

    private func show(_ status: EngineStatus) {
        guard status != currentStatus else { return }
        currentStatus = status
        statusBroadcast.send(status)
        switch status {
        case .idle, .working: break
        default: parts.log(.paused(status))
        }
    }

    // MARK: Steps

    private func recover() async throws {
        alarms.cancel(.recovery)
        guard let open = try await upkeep.recover() else { return failures[.recovery] = nil }
        mustCheckFolders = true
        if open > 0 { setRetry(.recovery) } else { failures[.recovery] = nil }
    }

    /// Filing into the other folders goes on, whatever this finds out.
    private func checkFolders() async throws {
        // Only this step changes it.
        var upkeep = upkeep
        defer { self.upkeep = upkeep }
        if try await upkeep.checkFolders() {
            failures[.folders] = nil
            setAlarm(.folders, .seconds(60 * 60))
        } else {
            setRetry(.folders)
        }
    }

    /// What the user has done in the library without the app.
    private func compare() async throws {
        setAlarm(.comparison, .seconds(60 * 60))
        do {
            let report = try await librarian(parts.recognizer).compare()
            unchecked = try report.unchecked.compactMap { try parts.store.document($0) }
            // Only a scan knows what to do with them.
            if !report.inInbox.isEmpty { mustScan = true }
            (mustReadTexts, lastText) = (true, nil)
        } catch where !(error is CancellationError) && !error.concernsEverything {
            parts.log(.failed(String(describingWithoutContent: error)))
        }
    }

    private func librarian(_ recognizer: any TextRecognizer) -> Librarian {
        Librarian(
            files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer, recognizer: recognizer,
            clock: parts.now, openedText: openedText)
    }

    /// Reads one document of the library for the search. Only if nothing else can be done, so that a new letter
    /// waits for one at most. Nobody waits for these texts, so the status does not say why they are not read.
    ///
    /// - Returns: False if there is nothing to do now.
    private func readText() async throws -> Bool {
        guard mustReadTexts, neverEnding.isEmpty, !alarms.isSet(.memory) else { return false }
        guard let next = try parts.store.documentsWithoutText(after: lastText, limit: 1).first else {
            mustReadTexts = false
            return false
        }
        guard WorkPolicy.mayWork(parts.conditions(), userAskedNow: false) else {
            setAlarm(.conditions, .seconds(60))
            return false
        }
        let hooks = DocumentProcessor.Hooks(neverEnds: { [weak self, modelNumber] in await self?.neverEnds(next.id, $0, $1, of: modelNumber) })
        do {
            try await makeRoomForText(next.id)
        } catch where !(error is CancellationError) && !error.concernsEverything {
            // The model does not free its memory, and every text would need that. The next comparison tries again.
            parts.log(.failed(String(describingWithoutContent: error)))
            mustReadTexts = false
            return true
        }
        do {
            let portion = try await librarian(processor.recognizer(hooks)).readTexts(after: lastText, atMost: 1)
            lastText = portion.last
            if portion.last == nil { mustReadTexts = false }
        } catch where !(error is CancellationError) && !error.concernsEverything {
            // The others must not wait for this one. The next comparison tries it again.
            parts.log(.failed(String(describingWithoutContent: error)))
            lastText = next.id
        }
        return true
    }

    private func scan() async throws {
        // Also if this fails.
        setAlarm(.scan, .seconds(10 * 60))
        try parts.roots.check(in: parts.files)
        let result = try await scanner.scan(parts.roots.inbox), now = parts.now()
        // Only this step uses it.
        var intake = intake
        defer { self.intake = intake }
        findings = try await intake.take(result)
        isWaitingForMainFolders = false
        let held = findings.ready.filter { failures[.document($0.key), default: 0] > 0 }
        let overdue = try waitingList.update(result, otherApp: Array(held.values), findings, now)
        if !overdue.isEmpty { try await intake.showWaiting(overdue) }
        // The date can be over, or wrong because somebody has set the clock.
        let pauses = [result.nextCheck?.timeIntervalSince(now), findings.nextCheck, 10 * 60].compactMap(\.self)
        setAlarm(.scan, .seconds(max(pauses.min() ?? 0, 1)))
    }

    /// Also says why nothing happens if there are documents, but none can be processed now.
    private func nextDocument() throws -> DocumentID? {
        let planned = try parts.store.plannedEntries()
        // Not only at the start: a move of the user can be interrupted as well.
        if !planned.isEmpty, !alarms.isSet(.recovery) {
            mustRecover = true
            return nil
        }
        // Also if its own document is the only one that waits.
        if stuckCall != nil {
            show(.modelProblem(.notReady))
            return nil
        }
        let ready = try parts.store.documents(in: [.pending]).filter { document in
            findings.ready[document.id] != nil && !alarms.isSet(.document(document.id)) && !neverEnding.contains(document.id)
                && !planned.contains { $0.documentID == document.id }
        }
        // A file that another app keeps costs 30 seconds each time. Several of them would never let
        // the others have their turn.
        func count(_ document: Document) -> Int { failures[.document(document.id)] ?? 0 }
        let waiting = ready.min { count($0) < count($1) }
        guard let waiting else {
            // What happens now can bring new ones.
            if mustScan { return nil }
            userAskedNow = false
            failures[.pause] = nil
            show(.idle)
            return nil
        }
        // Each of them keeps a thread and memory for ever.
        if neverEnding.count > 1 {
            show(.waitingForConditions)
            return nil
        }
        if let modelProblem, alarms.isSet(.model) {
            show(.modelProblem(modelProblem))
            return nil
        }
        if alarms.isSet(.memory) {
            show(.waitingForConditions)
            return nil
        }
        guard WorkPolicy.mayWork(parts.conditions(), userAskedNow: userAskedNow) else {
            show(.waitingForConditions)
            setAlarm(.conditions, .seconds(60))
            return nil
        }
        return waiting.id
    }

    // MARK: One document

    private func process(_ id: DocumentID) async throws {
        show(.working(id))
        let hooks = DocumentProcessor.Hooks(
            hasBegun: { [weak self] in await self?.hasBegun(id, $0) },
            beforeText: { [weak self] in try await self?.makeRoomForText(id) },
            beforeModel: { [weak self] in try await self?.waitForMemory(id) },
            neverEnds: { [weak self, modelNumber] in await self?.neverEnds(id, $0, $1, of: modelNumber) })
        let task = Task(priority: priority) { [processor, classifier] in
            try await processor.process(id, with: classifier, hooks: hooks)
        }
        work = task
        defer { (work, attempt) = (nil, nil) }
        // `stop` can have come before there was anything to cancel.
        if Task.isCancelled { task.cancel() }
        let outcome: DocumentProcessor.Outcome
        do {
            outcome = try await task.value
        } catch where !(error is CancellationError) && !error.concernsEverything {
            // The others must not wait for this one.
            parts.log(.failed(String(describingWithoutContent: error)))
            return setRetry(.document(id))
        }
        parts.log(.processed(id, outcome))
        failures[.pause] = nil
        if case .modelProblem(let problem) = outcome {
            // That of the model before this one does not matter.
            if !task.isCancelled { waitForModel(problem) }
            return
        }
        // Until the next scan, nobody knows what is there now.
        findings.ready[id] = nil
        failed.remove(id)
        switch outcome {
        case .filed, .review:
            // It does not wait for another app anymore.
            if failures.removeValue(forKey: .document(id)) != nil { mustScan = true }
            failures[.model] = nil
            modelProblem = nil
        case .changed:
            // At once, but only the first time.
            if failures[.document(id)] == nil { failures[.document(id)] = 0 } else { setRetry(.document(id)) }
            mustScan = true
        case .heldByOtherApp:
            failures[.document(id), default: 0] += 1
            setAlarm(.document(id), .seconds(60))
            mustScan = true
        case .onlyInICloud:
            mustScan = true
        case .modelProblem: break
        case .failed(let attempts, _):
            // Its file could be read, so it waits for nobody.
            failures[.document(id)] = nil
            failed.insert(id)
            setAlarm(.document(id), RetrySchedule.delay(afterFailures: attempts))
        case .moveUnfinished:
            mustRecover = true
        }
    }

    private func hasBegun(_ id: DocumentID, _ number: Int) { attempt = (id, number) }

    /// - Parameter model: Its number, which need not be that of the chosen one anymore.
    private func neverEnds(_ id: DocumentID, _ work: DocumentProcessor.Work, _ rest: Task<Void, Never>, of model: Int) {
        let call = UUID()
        neverEnding.insert(id)
        if work == .model, model == modelNumber { stuckCall = (call, id) }
        Task(priority: priority) { [weak self] in
            await rest.value
            await self?.hasEnded(call, id)
        }
    }

    private func hasEnded(_ call: UUID, _ id: DocumentID) {
        neverEnding.remove(id)
        if stuckCall?.id == call { stuckCall = nil }
        changesBroadcast.send(())
        wakeUp()
    }

    private func waitForModel(_ problem: ClassifierProblem) {
        modelProblem = problem
        // Only a server gets fewer questions with time. To ask the others costs nothing.
        let isOnServer = [.unreachable, .remoteModel, .modelLocationUnknown].contains(problem)
        setRetry(.model, atMost: .seconds(isOnServer ? 60 * 60 : 5 * 60))
    }

    /// The model stays in memory for a whole pile, because loading it for each letter would take longer than
    /// everything else. But not if the Mac has hardly room for both.
    ///
    /// - Throws: `ClassifierError.unavailable` if the memory cannot be freed. The document waits then, and it
    ///   is not its fault.
    private func makeRoomForText(_ id: DocumentID) async throws {
        let wasLow = lastLowMemory.map { parts.uptime() - $0 < 10 * 60 } ?? false
        guard wasLow || parts.memory < 16 << 30 else { return }
        let model = modelNumber
        do {
            try await freeMemory()
        } catch {
            try Task.checkCancellation()
            if let rest = (error as? TimeLimit.Exceeded)?.rest { neverEnds(id, .model, rest, of: model) }
            throw ClassifierError.unavailable(.notReady)
        }
    }

    /// Recognizing the text has taken a while, and the model needs gigabytes.
    private func waitForMemory(_ id: DocumentID) async throws {
        while alarms.isSet(.memory) {
            show(.waitingForConditions)
            let (end, continuation) = AsyncStream.makeStream(of: Never.self)
            memoryIsBack = continuation
            // Also ends when the task is cancelled.
            for await _ in end {}
            try Task.checkCancellation()
        }
        show(.working(id))
    }
}
