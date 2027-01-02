import Foundation

/// Finds out whether a file can be read as a document.
public protocol ReadabilityProbe: Sendable {
    /// True if the file is a complete, valid PDF or image, also if it needs a password. False if
    /// it is not, or if it cannot be read for a lasting reason. Never downloads and never changes
    /// the file.
    ///
    /// Throws if nobody can say it now, for example because another app keeps the file.
    ///
    /// - Parameter beforeParsing: To be called when the content was read, before code gets it that a broken
    ///   file could crash. If it throws, this does as well.
    func opens(_ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void) async throws -> Bool
}

/// What is in the inbox. Subfolders, hidden files and `.icloud` files are left out.
public struct ScanResult: Equatable, Sendable {
    /// Complete and readable. The scanner reports these again with every scan.
    public var ready: [FileEntry] = []
    /// The content is not on this Mac. Its download is requested.
    public var waitingForICloud: [FileEntry] = []
    /// Still changing, or not opened yet, for example because another app keeps the file.
    public var unsettled: [FileEntry] = []
    /// Unchanged for two minutes and still not a valid document. Read again every ten minutes.
    public var damaged: [FileEntry] = []
    public var unsupported: [FileEntry] = []
    /// The system says nothing about these items, not even what they are.
    public var unreadable: [URL] = []
    /// When to scan again at the latest. Can already be over if there was no time to open all
    /// files. `nil` if time alone changes nothing.
    public var nextCheck: Date?

    fileprivate mutating func check(at date: Date) { nextCheck = min(nextCheck ?? date, date) }
}

/// Decides which files in the inbox can be processed.
///
/// Every scan looks at the whole inbox and relies on no file event. In between, the scanner
/// remembers what it saw, so use one scanner as long as the app runs. It changes nothing in
/// the inbox. The only thing it asks for is the download of a placeholder.
public actor InboxScanner {
    private static let settlingTime: TimeInterval = 5
    private static let timeUntilDamaged: TimeInterval = 2 * 60
    private static let timeBetweenReadsOfDamaged: TimeInterval = 10 * 60
    private static let timeBetweenRequests: TimeInterval = 60 * 60
    private static let timeUntilRetry: TimeInterval = 60
    /// No event is promised when a download is finished.
    private static let timeBetweenLooks: ClosedRange<TimeInterval> = 10...60

    /// If any of this changes, the content can be another one.
    private struct Version: Equatable {
        let fileID: UInt64, size: Int64, modified: Date, isLocal: Bool

        init(_ entry: FileEntry) {
            (fileID, size, modified, isLocal) = (entry.fileID, entry.size, entry.modified, entry.isLocal)
        }
    }
    private struct Observation {
        let version: Version
        let since: Date
        var opens = false
        var failures: (first: Date, last: Date)?
        /// The uptime when the probe was last asked.
        var lastAttempt = -TimeInterval.infinity

        /// A single failure proves nothing, however long ago the last scan was.
        var isDamaged: Bool { failures.map { $0.last >= $0.first + timeUntilDamaged } ?? false }

        /// Stays so for this version, unless a damaged file opens later.
        var isDecided: Bool { opens || isDamaged }

        /// False if the file changed or had to start again in between.
        func isSame(as other: Observation) -> Bool { version == other.version && since == other.since }

        func heldStill(_ now: Date) -> Bool { isDecided || now >= since + settlingTime }

        func mustBeOpened(_ now: Date) -> Bool {
            guard !opens else { return false }
            guard isDamaged, let last = failures?.last else { return true }
            return now < last || now >= last + timeBetweenReadsOfDamaged
        }
    }

    private let files: any FileStore
    private let probe: any ReadabilityProbe
    private let clock: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    private let patience: Duration
    private var observations: [URL: Observation] = [:]
    /// Files that the probe reads at this moment, also if the scan that asked for it is over.
    private var probing: Set<URL> = []
    /// When a download may be requested again, for files and for folders above the inbox.
    private var nextRequests: [URL: Date] = [:]
    private var lastTime: (now: Date, uptime: TimeInterval)?

    /// - Parameters:
    ///   - clock: The clock on the wall.
    ///   - uptime: In seconds, without the time that the Mac slept, as `ProcessInfo.systemUptime`.
    ///     If it does not go along with `clock`, the Mac slept or somebody set the clock. A test
    ///     that moves one has to move both.
    public init(
        files: any FileStore, probe: any ReadabilityProbe, clock: @escaping @Sendable () -> Date,
        uptime: @escaping @Sendable () -> TimeInterval
    ) {
        self.init(files: files, probe: probe, clock: clock, uptime: uptime, patience: .seconds(2))
    }

    /// - Parameter patience: How long a scan waits for the probe, for all files together.
    init(
        files: any FileStore, probe: any ReadabilityProbe, clock: @escaping @Sendable () -> Date,
        uptime: @escaping @Sendable () -> TimeInterval, patience: Duration
    ) {
        self.files = files
        self.probe = probe
        self.clock = clock
        self.uptime = uptime
        self.patience = patience
    }

    init(_ parts: EngineParts, patience: Duration = .seconds(2)) {
        let probe = CarefulProbe(base: parts.probe, files: parts.files, store: parts.store)
        self.init(files: parts.files, probe: probe, clock: parts.now, uptime: parts.uptime, patience: patience)
    }

    /// Throws `FileStoreError` if the inbox itself cannot be listed. With `.notLocal`, the
    /// download of the folder is requested. Single items never cause an error.
    public func scan(_ inbox: URL) async throws -> ScanResult {
        let now = currentTime()
        var (result, held) = try look(at: inbox, now)
        // Not before the look, which can take longer than that in a slow folder.
        let deadline = ContinuousClock.now + patience
        // Files that another app keeps must not come first every time.
        held.sort { $0.seen.lastAttempt < $1.seen.lastAttempt }
        for (entry, kind, seen) in held {
            if mayOpen(entry.url, seen, now) {
                if ContinuousClock.now < deadline {
                    await open(entry.url, as: kind, seen, until: deadline)
                } else if seen.lastAttempt == -.infinity {
                    // It was never asked, so the next scan need not wait for anything. Not for the
                    // others, or many files that do not open would keep the scans going for ever.
                    result.check(at: now)
                }
            }
            try Task.checkCancellation()
            sort(entry, now, into: &result)
        }
        for list in [\ScanResult.ready, \.unsettled, \.damaged] {
            result[keyPath: list].sort { $0.url.lastPathComponent < $1.url.lastPathComponent }
        }
        return result
    }

    // MARK: Looking

    /// Everything that can be said without opening a file, and the files that held still.
    private func look(at inbox: URL, _ now: Date) throws -> (ScanResult, held: [(entry: FileEntry, kind: FileKind, seen: Observation)]) {
        var result = ScanResult(), held: [(entry: FileEntry, kind: FileKind, seen: Observation)] = []
        var present: Set<URL> = []
        let names = try names(in: inbox, now).sorted()
        for name in names where !name.hasPrefix(".") && !name.hasSuffix(".icloud") {
            let url = inbox.appending(path: name, directoryHint: .notDirectory)
            let entry: FileEntry
            do {
                // It can disappear after its name was read.
                guard let found = try files.entry(at: url) else { continue }
                entry = found
            } catch {
                present.insert(url)
                result.unreadable.append(url)
                result.check(at: now + Self.timeUntilRetry)
                continue
            }
            if entry.isHidden || entry.isDirectory { continue }
            guard let kind = entry.kind else {
                result.unsupported.append(entry)
                continue
            }
            present.insert(url)
            let seen = observe(entry)
            if !entry.isLocal {
                requestDownload(of: url, now)
                result.waitingForICloud.append(entry)
                // Often at first, then less often: a tenth of the time that it waits already.
                let pause = now.timeIntervalSince(seen.since) / 10
                result.check(at: now + min(max(pause, Self.timeBetweenLooks.lowerBound), Self.timeBetweenLooks.upperBound))
            } else if seen.heldStill(now) {
                held.append((entry, kind, seen))
            } else {
                sort(entry, now, into: &result)
            }
        }
        observations = observations.filter { present.contains($0.key) }
        nextRequests = nextRequests.filter { present.contains($0.key) }
        return (result, held)
    }

    private func names(in inbox: URL, _ now: Date) throws -> [String] {
        do {
            return try files.names(in: inbox)
        } catch FileStoreError.notLocal {
            if let folder = try? files.placeholder(onTheWayTo: inbox) { requestDownload(of: folder, now) }
            throw FileStoreError.notLocal
        }
    }

    /// Reads both clocks, directly one after the other. If they do not go along, the Mac slept or
    /// somebody set the clock, and all files have to hold still again: while the Mac sleeps, nobody
    /// writes, so a file that did not change says nothing. What was already decided stays.
    private func currentTime() -> Date {
        let now = clock(), uptime = uptime()
        if let lastTime, abs(now.timeIntervalSince(lastTime.now) - (uptime - lastTime.uptime)) > 1 {
            observations = observations.mapValues {
                $0.isDecided ? $0 : Observation(version: $0.version, since: now)
            }
        }
        lastTime = (now, uptime)
        return now
    }

    private func observe(_ entry: FileEntry) -> Observation {
        let version = Version(entry), known = observations[entry.url]
        // The next placeholder at this place is another download.
        if entry.isLocal || known?.version.fileID != version.fileID { nextRequests[entry.url] = nil }
        if let known, known.version == version { return known }
        // The time of this look, not that of the scan: a slow disk can take longer than 5 seconds.
        let new = Observation(version: version, since: clock())
        observations[entry.url] = new
        return new
    }

    private func requestDownload(of url: URL, _ now: Date) {
        if let next = nextRequests[url], now < next, next <= now + Self.timeBetweenRequests { return }
        do {
            try files.requestDownload(url)
            nextRequests[url] = now + Self.timeBetweenRequests
        } catch {
            nextRequests[url] = now + Self.timeUntilRetry
        }
    }

    // MARK: Opening

    /// - Parameter seen: What the scan saw when it began. Meanwhile, another scan
    ///   can have seen a change, noticed that the Mac slept, or opened the file.
    private func mayOpen(_ url: URL, _ seen: Observation, _ now: Date) -> Bool {
        guard let known = observations[url], known.isSame(as: seen) else { return false }
        return known.mustBeOpened(now) && !probing.contains(url)
    }

    /// Returns when the probe is done or takes too long. In that case it goes on, and the next
    /// scan finds its answer.
    private func open(_ url: URL, as kind: FileKind, _ seen: Observation, until deadline: ContinuousClock.Instant) async {
        let (answers, end) = AsyncStream.makeStream(of: Never.self)
        probing.insert(url)
        observations[url]?.lastAttempt = uptime()
        let attempt = Task {
            let opens = try? await probe.opens(url, as: kind) {}
            probing.remove(url)
            if let opens, !Task.isCancelled { remember(opens, url, seen) }
            end.finish()
        }
        let limit = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            end.finish()
        }
        for await _ in answers {}
        limit.cancel()
        if Task.isCancelled { attempt.cancel() }
    }

    /// - Parameter seen: What the scanner knew when the probe began.
    private func remember(_ opens: Bool, _ url: URL, _ seen: Observation) {
        // Also notices if the Mac slept since the scan began. Then the answer does not count.
        let now = currentTime()
        guard let known = observations[url], known.isSame(as: seen) else { return }
        do {
            // The last look can be some time ago.
            guard let entry = try files.entry(at: url) else {
                observations[url] = nil
                return
            }
            guard Version(entry) == known.version else {
                _ = observe(entry)
                return
            }
        } catch {
            observations[url] = Observation(version: known.version, since: now)
            return
        }
        observations[url]?.opens = opens
        observations[url]?.failures = opens ? nil : (known.failures?.first ?? now, now)
    }

    /// Puts a local file where it belongs after all that is known now.
    private func sort(_ entry: FileEntry, _ now: Date, into result: inout ScanResult) {
        // It can be gone since the scan began.
        guard let seen = observations[entry.url] else { return }
        /// Never in the past, for example if the probe was asked and could not answer.
        func check(at date: Date) { result.check(at: date > now ? date : now + Self.settlingTime) }
        if seen.version != Version(entry) || !seen.heldStill(now) {
            result.unsettled.append(entry)
            check(at: seen.since + Self.settlingTime)
        } else if seen.opens {
            result.ready.append(entry)
        } else if seen.isDamaged, let last = seen.failures?.last {
            result.damaged.append(entry)
            check(at: probing.contains(entry.url) ? now : last + Self.timeBetweenReadsOfDamaged)
        } else {
            result.unsettled.append(entry)
            let first = probing.contains(entry.url) ? nil : seen.failures?.first
            check(at: first.map { $0 + Self.timeUntilDamaged } ?? now)
        }
    }
}
