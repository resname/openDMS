import CoreServices
import Foundation

enum FolderAccess: Equatable, Sendable {
    case noFolder
    /// The folder was really listed.
    case granted(String)
    /// macOS accepted the saved permission, but the folder cannot be read yet. The app keeps trying.
    case notReadableYet
    /// macOS did not accept the saved permission.
    case lost(String)
}

/// What the window shows.
struct Snapshot: Equatable, Sendable {
    var access = FolderAccess.noFolder
    var run: Int?
    var lines: [LogLine] = []
    var summary = ""
    var alreadyThere = 0
    var rehashesDue = 0
    /// Something that makes the measurements unreliable until it is gone.
    var folderProblem: String?
    var saveProblem: String?
}

/// Connects the folder, the triggers and the clock with a `ProbeRun`.
///
/// Everything runs in order on one queue. Reads and download requests can block
/// for a long time, so they run on a queue of their own and never delay a scan.
actor ProbeEngine {
    static let timerInterval: TimeInterval = 600

    private nonisolated let queue = DispatchSerialQueue(label: "probe.engine")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let slowWork = OperationQueue()

    private let store: RunStore
    private let version: String
    private let startEvents: @Sendable (FSEventStreamRef) -> Bool
    private let publish: @Sendable (Snapshot) -> Void

    private var access = FolderAccess.noFolder
    /// Set until the folder could be listed for the first time: the text to log
    /// then, and the time from which waiting counts.
    private var unconfirmed: (access: String, since: Date)?
    private var nextFolderDownload = Date.distantPast
    private var run: ProbeRun?
    private var folder: URL?
    private var watcher: FolderWatcher?
    private var clock: DispatchSourceTimer?
    private var nextTimerScan = Date.distantFuture
    private var nextRoutineSave = Date.distantPast
    private var savedLineCount = 0
    private var folderProblem: String?
    private var saveProblem: String?
    private var lastSnapshot: Snapshot?

    /// Tests replace `startEvents` to make file events fail.
    init(
        store: RunStore, version: String,
        startEvents: @escaping @Sendable (FSEventStreamRef) -> Bool = { FSEventStreamStart($0) },
        publish: @escaping @Sendable (Snapshot) -> Void
    ) {
        self.startEvents = startEvents
        self.store = store
        self.version = version
        self.publish = publish
        slowWork.maxConcurrentOperationCount = 4
        slowWork.qualityOfService = .utility
    }

    /// Runs work in the order of the calls, for notifications that arrive on the main thread.
    nonisolated func post(_ work: @escaping @Sendable (isolated ProbeEngine) -> Void) {
        queue.async { self.assumeIsolated { work($0) } }
    }

    // MARK: Start and end

    /// Loads the observations of earlier launches.
    func load(launchedAt time: Date) {
        do {
            run = try store.loadLast()
            run?.resumeAfterLaunch()
        } catch {
            // The unreadable file stays. The next run gets the next number.
            saveProblem = "The observations of the last run cannot be read (\(FolderReader.code(of: error)))."
        }
        savedLineCount = run?.lines.count ?? 0
        run?.note("app opened, version \(version)", trigger: .launch, at: time)
        didChange()
    }

    /// Whether choosing this folder would end the current run.
    func belongsToOtherRun(_ folder: URL) throws -> Bool {
        guard let run else { return false }
        return try FolderReader.id(of: folder) != run.folderID
    }

    /// Starts watching a folder that the user just chose. Throws if it cannot be
    /// read; then nothing changes and an earlier folder is still watched.
    func watchChosen(_ folder: URL) throws {
        _ = try FolderReader.id(of: folder)
        _ = try FolderReader.list(folder)
        watch(folder, since: Date(), access: "Access granted")
    }

    /// Starts watching the folder from the last launch. If it cannot be read yet, for
    /// example right after a restart, this tries again every second.
    func watchRestored(_ folder: URL, since time: Date, access: String = "Access restored") {
        watch(folder, since: time, access: access)
    }

    private func watch(_ folder: URL, since time: Date, access: String) {
        stopWatching()
        self.folder = folder
        self.access = .notReadableYet
        folderProblem = nil
        unconfirmed = (access, time)
        // Waiting counts from here, even if the folder cannot be read yet.
        run?.startWatching(at: time)
        confirmAccess()

        let clock = DispatchSource.makeTimerSource(queue: queue)
        clock.schedule(deadline: .now() + 1, repeating: 1)
        clock.setEventHandler { [weak self] in self?.assumeIsolated { $0.tick() } }
        clock.resume()
        self.clock = clock
    }

    /// Begins the observation as soon as the folder can be listed.
    private func confirmAccess() {
        guard let folder, let (text, since) = unconfirmed else { return }
        let id: UInt64
        do {
            id = try FolderReader.id(of: folder)
            _ = try FolderReader.list(folder)
        } catch {
            return report(folderError: error, trigger: .launch)
        }
        unconfirmed = nil
        folderProblem = nil
        let place = FolderReader.isInICloudDrive(folder) ? "folder is in iCloud Drive" : "folder is NOT in iCloud Drive"
        access = .granted("\(text) (\(place))")

        if run?.folderID != id {
            run?.stopWatching(at: Date())
            save()
            startRun(folderID: id, at: since)
            run?.startWatching(at: since)
        }
        run?.note("\(text), \(place)", at: Date())

        // Events first, so nothing can arrive unnoticed between the scan and the events.
        watcher = FolderWatcher(folder: folder, queue: queue, start: startEvents) { [weak self] in
            self?.assumeIsolated { $0.scan(.event) }
        }
        if watcher == nil { run?.note("no file events from macOS", isProblem: true, at: Date()) }
        scan(.launch)
        nextTimerScan = Date() + Self.timerInterval
    }

    func accessLost(_ reason: String) {
        access = .lost(reason)
        note("access lost: \(reason)", isProblem: true)
    }

    func note(_ event: String, isProblem: Bool) {
        run?.note(event, isProblem: isProblem, at: Date())
        didChange()
    }

    /// Begins a new run in the same folder. The old run stays on disk.
    func startNewRun() {
        guard folder != nil, unconfirmed == nil, let id = run?.folderID else { return }
        run?.stopWatching(at: Date())
        save()
        startRun(folderID: id, at: Date())
        run?.startWatching(at: Date())
        scan(.launch)
    }

    func close(at time: Date) {
        stopWatching()
        run?.note("app closed", at: time)
        didChange()
    }

    private func startRun(folderID: UInt64, at time: Date) {
        run = ProbeRun(number: max(store.lastNumber, run?.number ?? 0) + 1, folderID: folderID, at: time)
        savedLineCount = 0
        run?.note("run started, version \(version)", at: time)
    }

    private func stopWatching() {
        clock?.cancel()
        clock = nil
        watcher = nil
        guard folder != nil else { return }
        folder = nil
        unconfirmed = nil
        run?.stopWatching(at: Date())
        save()
    }

    // MARK: Triggers

    func macFallsAsleep(at time: Date) {
        guard folder != nil else { return }
        run?.macFallsAsleep(at: time)
        didChange()
    }

    /// Also called when the user is evidently there, in case macOS did not report the wake.
    func macWakesUp(at time: Date) {
        guard folder != nil, run?.isActive == false else { return }
        run?.macWakesUp(at: time)
        if unconfirmed != nil { return confirmAccess() }
        scan(.wake)
        nextTimerScan = Date() + Self.timerInterval
    }

    private func scan(_ trigger: Trigger) {
        guard let listing = look(trigger) else { return }
        run?.scan(listing, trigger: trigger)
        startSlowWork(trigger)
        didChange()
    }

    /// Every second: measure arrivals, follow known files and start what is due.
    private func tick() {
        if unconfirmed != nil { return confirmAccess() }
        // The clock can run a moment before macOS reports the wake. That scan belongs to the wake.
        guard run?.isActive == true else { return }
        let now = Date()
        if now >= nextTimerScan {
            nextTimerScan = now + Self.timerInterval
            return scan(.timer)
        }
        guard let listing = look(.timer) else { return }
        run?.follow(listing)
        startSlowWork(.timer)
        didChange()
    }

    /// Lists the folder. A failed listing says nothing about the files, so it changes none of them.
    private func look(_ trigger: Trigger) -> Listing? {
        guard let folder else { return nil }
        do {
            let listing = try FolderReader.list(folder)
            if folderProblem != nil {
                folderProblem = nil
                run?.note("folder can be read again", trigger: trigger, at: Date())
            }
            return listing
        } catch {
            report(folderError: error, trigger: trigger)
            return nil
        }
    }

    private func report(folderError error: any Error, trigger: Trigger) {
        let problem = FolderReader.code(of: error)
        if folderProblem != problem {
            folderProblem = problem
            run?.note("folder cannot be read: \(problem)", trigger: trigger, isProblem: true, at: Date())
        }
        // iCloud can turn a whole folder into a placeholder.
        if let folder, Date() >= nextFolderDownload {
            nextFolderDownload = Date() + 60
            slowWork.addOperation { try? FileManager.default.startDownloadingUbiquitousItem(at: folder) }
        }
        didChange()
    }

    // MARK: Downloads and reads

    private func startSlowWork(_ trigger: Trigger) {
        guard let folder, let number = run?.number else { return }
        for (file, name) in run?.downloadsToRequest(at: Date()) ?? [] {
            slowWork.addOperation {
                var problem: String?
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: folder.appending(path: name))
                } catch {
                    problem = FolderReader.code(of: error)
                }
                let time = Date()
                self.post { [problem] engine in
                    guard engine.run?.number == number else { return }
                    engine.run?.downloadRequestFinished(file: file, error: problem, trigger: trigger, at: time)
                    engine.didChange()
                }
            }
        }
        for request in run?.readsToStart(at: Date()) ?? [] {
            slowWork.addOperation {
                let outcome = FolderReader.read(request, in: folder)
                let time = Date()
                self.post { engine in
                    guard engine.run?.number == number else { return }
                    engine.run?.readFinished(request, outcome, at: time)
                    engine.didChange()
                }
            }
        }
    }

    // MARK: Results

    func report() -> (run: Int, text: String)? {
        run.map { ($0.number, $0.report(version: version)) }
    }

    /// Saves new observations at once, and otherwise a sign of life every 30 seconds.
    private func didChange() {
        let now = Date()
        run?.signOfLife(at: now)
        if let run, run.lines.count != savedLineCount || now >= nextRoutineSave { save() }

        let snapshot = Snapshot(
            access: access, run: run?.number, lines: run?.lines ?? [], summary: run?.summary(version: version) ?? "",
            alreadyThere: run?.alreadyThere?.count ?? 0,
            rehashesDue: run?.files.reduce(0) { $0 + $1.rehashesDue.count } ?? 0,
            folderProblem: folderProblem, saveProblem: saveProblem
        )
        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            publish(snapshot)
        }
    }

    private func save() {
        guard let run else { return }
        do {
            try store.save(run)
            savedLineCount = run.lines.count
            nextRoutineSave = Date() + 30
            saveProblem = nil
        } catch {
            saveProblem = "Observations cannot be saved (\(FolderReader.code(of: error)))."
        }
    }
}
