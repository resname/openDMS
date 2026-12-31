import Foundation

/// Finds out whether a file can be read as a document.
public protocol ReadabilityProbe: Sendable {
    /// True if the file is a complete, valid PDF or image, also if it needs a password. False if
    /// it is not, or if it cannot be read for a lasting reason. Never downloads and never changes
    /// the file.
    ///
    /// Throws if nobody can say it now, for example because another app keeps the file.
    func opens(_ url: URL, as kind: FileKind) async throws -> Bool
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
    /// When to scan again at the latest. Can already be over if files took long to read. `nil`
    /// if time alone changes nothing.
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

        /// A single failure proves nothing, however long ago the last scan was.
        var isDamaged: Bool { failures.map { $0.last >= $0.first + timeUntilDamaged } ?? false }

        /// Stays so for this version, unless a damaged file opens later.
        var isDecided: Bool { opens || isDamaged }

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
    private var lastLook: (now: Date, uptime: TimeInterval)?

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

    /// - Parameter patience: How long a scan waits for the probe of one file.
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

    /// Throws `FileStoreError` if the inbox itself cannot be listed. With `.notLocal`, the
    /// download of the folder is requested. Single items never cause an error.
    public func scan(_ inbox: URL) async throws -> ScanResult {
        let now = clock()
        var (result, held) = try look(at: inbox, now)
        for (entry, kind) in held {
            // Other scans can run meanwhile, and one of them may have opened the file.
            if !probing.contains(entry.url), let seen = observations[entry.url], seen.mustBeOpened(now) {
                await open(entry, as: kind, seen)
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
    private func look(at inbox: URL, _ now: Date) throws -> (ScanResult, held: [(FileEntry, FileKind)]) {
        var result = ScanResult(), held: [(FileEntry, FileKind)] = [], present: Set<URL> = []
        let names = try names(in: inbox, now).sorted()
        startAgainAfterAJump(now)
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
            let seen = observe(entry, now)
            if !entry.isLocal {
                requestDownload(of: url, now)
                result.waitingForICloud.append(entry)
                // Often at first, then less often: a tenth of the time that it waits already.
                let pause = now.timeIntervalSince(seen.since) / 10
                result.check(at: now + min(max(pause, Self.timeBetweenLooks.lowerBound), Self.timeBetweenLooks.upperBound))
            } else if seen.heldStill(now) {
                held.append((entry, kind))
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

    /// While the Mac sleeps, nobody writes, so a file that did not change says nothing. After the
    /// clock was set, the old times are wrong. What was already decided about a file stays.
    private func startAgainAfterAJump(_ now: Date) {
        let uptime = uptime()
        defer { lastLook = (now, uptime) }
        guard let lastLook, abs(now.timeIntervalSince(lastLook.now) - (uptime - lastLook.uptime)) > 1 else { return }
        observations = observations.mapValues {
            $0.isDecided ? $0 : Observation(version: $0.version, since: now)
        }
    }

    private func observe(_ entry: FileEntry, _ now: Date) -> Observation {
        let version = Version(entry), known = observations[entry.url]
        // The next placeholder at this place is another download.
        if entry.isLocal || known?.version.fileID != version.fileID { nextRequests[entry.url] = nil }
        if let known, known.version == version { return known }
        let new = Observation(version: version, since: now)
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

    /// Returns when the probe is done or takes too long. In that case it goes on, and the next
    /// scan finds its answer.
    private func open(_ entry: FileEntry, as kind: FileKind, _ seen: Observation) async {
        let url = entry.url, (answers, end) = AsyncStream.makeStream(of: Never.self)
        probing.insert(url)
        let attempt = Task {
            let opens = try? await probe.opens(url, as: kind)
            probing.remove(url)
            if let opens, !Task.isCancelled { remember(opens, url, seen) }
            end.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: patience)
            end.finish()
        }
        for await _ in answers {}
        limit.cancel()
        if Task.isCancelled { attempt.cancel() }
    }

    /// - Parameter before: What the scanner knew when the probe began.
    private func remember(_ opens: Bool, _ url: URL, _ before: Observation) {
        // Not if the file changed or the Mac slept meanwhile.
        guard let known = observations[url], known.version == before.version, known.since == before.since else { return }
        let now = clock()
        do {
            // The last look can be some time ago.
            guard let entry = try files.entry(at: url) else {
                observations[url] = nil
                return
            }
            guard Version(entry) == known.version else {
                _ = observe(entry, now)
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
        if seen.version != Version(entry) || !seen.heldStill(now) {
            result.unsettled.append(entry)
            result.check(at: seen.since + Self.settlingTime)
        } else if seen.opens {
            result.ready.append(entry)
        } else if seen.isDamaged, let last = seen.failures?.last {
            result.damaged.append(entry)
            result.check(at: probing.contains(entry.url) ? now + Self.settlingTime : last + Self.timeBetweenReadsOfDamaged)
        } else {
            result.unsettled.append(entry)
            let first = probing.contains(entry.url) ? nil : seen.failures?.first
            result.check(at: first.map { $0 + Self.timeUntilDamaged } ?? now + Self.settlingTime)
        }
    }
}
