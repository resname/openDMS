import Foundation

/// Finds out whether a file can be read as a document.
public protocol ReadabilityProbe: Sendable {
    /// True if the file is a complete, valid PDF or image, also if it needs a password. False
    /// also if its content cannot be reached. Never downloads and never changes the file.
    func opens(_ url: URL, as kind: FileKind) async -> Bool
}

/// What is in the inbox. Subfolders, hidden files and `.icloud` files are left out.
public struct ScanResult: Equatable, Sendable {
    /// Complete and readable. The scanner reports these again with every scan.
    public var ready: [FileEntry] = []
    /// The content is not on this Mac. Its download is requested.
    public var waitingForICloud: [FileEntry] = []
    /// Still changing, or not readable yet.
    public var unsettled: [FileEntry] = []
    /// Unchanged for two minutes and still not readable.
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
        var firstFailure: Date?
    }

    private let files: any FileStore
    private let probe: any ReadabilityProbe
    private let clock: @Sendable () -> Date
    private var observations: [URL: Observation] = [:]
    /// When a download may be requested again, for files and for folders above the inbox.
    private var nextRequests: [URL: Date] = [:]

    public init(files: any FileStore, probe: any ReadabilityProbe, clock: @escaping @Sendable () -> Date) {
        self.files = files
        self.probe = probe
        self.clock = clock
    }

    /// Throws `FileStoreError` if the inbox itself cannot be listed. With `.notLocal`, the
    /// download of the folder is requested. Single items never cause an error.
    public func scan(_ inbox: URL) async throws -> ScanResult {
        let now = clock()
        var (result, settled) = try look(at: inbox, now)
        for (entry, kind) in settled {
            // Other scans can run meanwhile.
            let opens = await probe.opens(entry.url, as: kind)
            try Task.checkCancellation()
            judge(entry, opens: opens, now, &result)
        }
        for list in [\ScanResult.ready, \.unsettled] {
            result[keyPath: list].sort { $0.url.lastPathComponent < $1.url.lastPathComponent }
        }
        return result
    }

    /// Everything that can be said without opening a file, and the files that have to be opened.
    private func look(at inbox: URL, _ now: Date) throws -> (ScanResult, settled: [(FileEntry, FileKind)]) {
        var result = ScanResult(), settled: [(FileEntry, FileKind)] = [], present: Set<URL> = []
        for name in try names(in: inbox, now).sorted() where !name.hasPrefix(".") && !name.hasSuffix(".icloud") {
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
            let observation = observe(entry, now)
            if !entry.isLocal {
                requestDownload(of: url, now)
                result.waitingForICloud.append(entry)
                // Often at first, then less often: a tenth of the time that it waits already.
                let pause = now.timeIntervalSince(observation.since) / 10
                result.check(at: now + min(max(pause, Self.timeBetweenLooks.lowerBound), Self.timeBetweenLooks.upperBound))
            } else if now < observation.since + Self.settlingTime {
                result.unsettled.append(entry)
                result.check(at: observation.since + Self.settlingTime)
            } else if observation.opens {
                result.ready.append(entry)
            } else {
                settled.append((entry, kind))
            }
        }
        observations = observations.filter { present.contains($0.key) }
        nextRequests = nextRequests.filter { present.contains($0.key) }
        return (result, settled)
    }

    private func names(in inbox: URL, _ now: Date) throws -> [String] {
        do {
            return try files.names(in: inbox)
        } catch FileStoreError.notLocal {
            if let folder = try? files.placeholder(onTheWayTo: inbox) { requestDownload(of: folder, now) }
            throw FileStoreError.notLocal
        }
    }

    private func observe(_ entry: FileEntry, _ now: Date) -> Observation {
        let version = Version(entry)
        // After the clock was set back, the old times would count for too long.
        if let known = observations[entry.url], known.version == version, known.since <= now { return known }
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

    /// Sorts a file that was just opened, or tried to be, into the result.
    private func judge(_ entry: FileEntry, opens: Bool, _ now: Date, _ result: inout ScanResult) {
        let version = Version(entry)
        // What the probe saw only counts if the file held still meanwhile.
        do {
            guard let current = try files.entry(at: entry.url) else { return }
            guard Version(current) == version, observations[entry.url]?.version == version else {
                return wait(until: now + Self.settlingTime)
            }
        } catch {
            return wait(until: now + Self.settlingTime)
        }
        if opens {
            observations[entry.url]?.opens = true
            result.ready.append(entry)
            return
        }
        let firstFailure = observations[entry.url]?.firstFailure ?? now
        observations[entry.url]?.firstFailure = firstFailure
        if now >= firstFailure + Self.timeUntilDamaged {
            result.damaged.append(entry)
        } else {
            wait(until: firstFailure + Self.timeUntilDamaged)
        }

        func wait(until date: Date) {
            result.unsettled.append(entry)
            result.check(at: date)
        }
    }
}
