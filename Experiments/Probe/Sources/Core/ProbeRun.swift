import CryptoKit
import Foundation

/// What started a check of the folder.
///
/// Only a full scan can discover a file, so in a `seen` line `timer` means the
/// 10-minute scan. In later lines about the same file it also stands for the
/// probe's own follow-up checks.
enum Trigger: String, Codable, CaseIterable, Sendable {
    case launch, wake, event, timer
}

enum FileKind: String, Codable, Sendable {
    case pdf, jpeg, png, heic, tiff
}

/// Changes whenever a file is replaced or written to.
struct FileVersion: Codable, Equatable, Sendable {
    var inode: UInt64
    var size: Int64
    var modifiedNanoseconds: Int64
}

struct FolderEntry: Sendable {
    var name: String
    var kind: FileKind
    var version: FileVersion
    /// The content is in iCloud only (`SF_DATALESS`). Such a file is never read.
    var isPlaceholder: Bool
}

struct Listing: Sendable {
    var started: Date
    var finished: Date
    var entries: [FolderEntry]
    /// Visible files of another type, and subfolders.
    var otherItems: Int
}

struct LogLine: Codable, Equatable, Sendable {
    var time: Date
    var file: Int?
    var kind: FileKind?
    var size: Int64?
    var event: String
    var trigger: Trigger?
}

struct ReadRequest: Equatable, Sendable {
    enum Purpose: Sendable { case firstRead, rehash }
    var file: Int
    var name: String
    var kind: FileKind
    var version: FileVersion
    var purpose: Purpose
}

enum ReadOutcome: Equatable, Sendable {
    case checksum(String)
    case changedMeanwhile
    case notOnThisMac
    case doesNotOpen
    /// An error code. Never contains a file name.
    case failed(String)
}

struct TrackedFile: Codable, Sendable {
    let number: Int
    var kind: FileKind
    var version: FileVersion
    var nameKey: String
    var isPlaceholder: Bool

    /// The last look at the folder that did not show this file yet.
    let arrivedAfter: Date
    let firstSeen: Date
    let firstSeenBy: Trigger
    /// When the content was missing, until the file was first ready. iCloud can
    /// also take the content away again.
    var downloads: [Period] = []
    var firstReady: Date?

    var unchangedSince: Date
    /// Set while the current content counts as ready.
    var checksum: String?
    var rehashesDue: [Date] = []
    var isGone = false
    var openFailureLogged = false
    var lastFailure: String?

    // Only valid while the app runs; not saved.
    var name: String?
    var isBeingRead = false
    var nextAttempt: Date?
    var downloadRequested = false

    private enum CodingKeys: String, CodingKey {
        case number, kind, version, nameKey, isPlaceholder, arrivedAfter, firstSeen, firstSeenBy
        case downloads, firstReady, unchangedSince, checksum, rehashesDue, isGone
        case openFailureLogged, lastFailure
    }

    var stillNeedsContent: Bool { !isGone && (checksum == nil || !rehashesDue.isEmpty) }
}

struct Period: Codable, Sendable {
    var start: Date
    var end: Date?
}

/// All observations of one experiment run, across several launches of the app.
///
/// It touches no files and has no clock, so tests can play any sequence of
/// events. It is saved as JSON and holds no file names, only salted checksums
/// of them.
struct ProbeRun: Codable, Sendable {
    static let quietTime: TimeInterval = 5
    static let rehashDelays: [TimeInterval] = [60, 600]

    /// A file that is in the folder but that no scan has discovered yet.
    struct WaitingArrival: Codable, Sendable {
        var inode: UInt64
        var nameKey: String
        var arrivedAfter: Date
    }

    struct KnownItem: Codable, Sendable {
        var inode: UInt64
        var nameKey: String
    }

    let number: Int
    let folderID: UInt64
    private let salt: String

    private(set) var lines: [LogLine] = []
    private(set) var files: [TrackedFile] = []
    private(set) var waitingArrivals: [WaitingArrival] = []
    /// Files from before the run. `nil` until the first scan. They are not part of the test.
    private(set) var alreadyThere: [KnownItem]?
    /// When the Mac was awake and the app was watching.
    private(set) var activePeriods: [Period] = []
    private(set) var otherItems = 0
    private(set) var rehashesOK = 0
    private(set) var rehashesImpossible = 0
    private(set) var incompleteReads = 0
    private(set) var replacedAfterReady = 0
    private(set) var problems = 0
    private var lastLook: Date?
    private var lastAlive: Date

    init(number: Int, folderID: UInt64, at time: Date) {
        self.number = number
        self.folderID = folderID
        salt = UUID().uuidString
        lastAlive = time
    }

    var isActive: Bool { activePeriods.last.map { $0.end == nil } ?? false }

    // MARK: App and Mac

    /// Call this first after loading a saved run. After a crash the last period is
    /// still open. It ended when the app last gave a sign of life.
    mutating func resumeAfterLaunch() {
        endActivePeriod(at: lastAlive)
    }

    /// The app starts watching: at launch, or when a folder is chosen.
    mutating func startWatching(at time: Date) {
        endActivePeriod(at: lastAlive)
        activePeriods.append(Period(start: time))
        lastAlive = max(lastAlive, time)
    }

    mutating func stopWatching(at time: Date) {
        endActivePeriod(at: time)
        lastAlive = max(lastAlive, time)
    }

    mutating func macFallsAsleep(at time: Date) {
        guard isActive else { return }
        endActivePeriod(at: time)
        note("Mac goes to sleep", at: time)
    }

    mutating func macWakesUp(at time: Date) {
        guard !isActive else { return }
        activePeriods.append(Period(start: time))
        note("Mac woke up", trigger: .wake, at: time)
    }

    mutating func signOfLife(at time: Date) {
        lastAlive = max(lastAlive, time)
    }

    /// A line that is not about one file.
    mutating func note(_ event: String, trigger: Trigger? = nil, isProblem: Bool = false, at time: Date) {
        lines.append(LogLine(time: time, event: event, trigger: trigger))
        if isProblem { problems += 1 }
    }

    private mutating func endActivePeriod(at time: Date) {
        guard let last = activePeriods.indices.last, activePeriods[last].end == nil else { return }
        activePeriods[last].end = max(time, activePeriods[last].start)
    }

    // MARK: Looking at the folder

    /// A full scan, started by one of the four triggers. Only this discovers files.
    mutating func scan(_ listing: Listing, trigger: Trigger) {
        otherItems = listing.otherItems
        guard alreadyThere != nil else {
            alreadyThere = listing.entries.map { KnownItem(inode: $0.version.inode, nameKey: nameKey($0.name)) }
            lastLook = listing.started
            return
        }
        recordArrivals(listing)
        alreadyThere = alreadyThere?.filter { item in
            listing.entries.contains { matches($0, item.inode, item.nameKey) }
        }

        let (unmatched, missing) = updateKnownFiles(listing, trigger: trigger)
        for index in missing { markGone(index, trigger: trigger, at: listing.finished) }
        for entry in unmatched { add(entry, trigger: trigger, at: listing.finished) }
    }

    /// The look at the folder that the probe takes every second. It measures when
    /// files arrive and follows files that are already known. A new file is only
    /// remembered as waiting, so this never hides a trigger that did not work.
    mutating func follow(_ listing: Listing) {
        guard alreadyThere != nil else { return }
        recordArrivals(listing)
        _ = updateKnownFiles(listing, trigger: .timer)
    }

    private mutating func recordArrivals(_ listing: Listing) {
        let unknown = listing.entries.filter { !isKnown($0) }
        waitingArrivals = waitingArrivals.filter { arrival in
            unknown.contains { matches($0, arrival.inode, arrival.nameKey) }
        }
        for entry in unknown {
            let key = nameKey(entry.name)
            guard !waitingArrivals.contains(where: { matches(entry, $0.inode, $0.nameKey) }) else { continue }
            waitingArrivals.append(WaitingArrival(
                inode: entry.version.inode, nameKey: key, arrivedAfter: lastLook ?? listing.started
            ))
        }
        lastLook = listing.started
    }

    /// Returns the entries that belong to no known file, and the known files that are missing.
    private mutating func updateKnownFiles(
        _ listing: Listing, trigger: Trigger
    ) -> (unmatched: [FolderEntry], missing: [Int]) {
        var rest = listing.entries.filter { !isAlreadyThere($0) }
        var missing: [Int] = []
        // The file ID survives renaming, so it goes first. The name finds a file that was replaced.
        for index in files.indices {
            if let match = rest.firstIndex(where: { $0.version.inode == files[index].version.inode }) {
                update(index, with: rest.remove(at: match), trigger: trigger, at: listing.finished)
            } else if !files[index].isGone {
                missing.append(index)
            }
        }
        missing.removeAll { index in
            guard let match = rest.firstIndex(where: { nameKey($0.name) == files[index].nameKey }) else {
                return false
            }
            update(index, with: rest.remove(at: match), trigger: trigger, at: listing.finished)
            return true
        }
        return (rest, missing)
    }

    private mutating func add(_ entry: FolderEntry, trigger: Trigger, at time: Date) {
        let arrival = waitingArrivals.firstIndex { matches(entry, $0.inode, $0.nameKey) }
            .map { waitingArrivals.remove(at: $0) }
        files.append(TrackedFile(
            number: files.count + 1, kind: entry.kind, version: entry.version,
            nameKey: nameKey(entry.name), isPlaceholder: false,
            arrivedAfter: arrival?.arrivedAfter ?? time, firstSeen: time, firstSeenBy: trigger,
            unchangedSince: time, name: entry.name
        ))
        let index = files.count - 1
        log("seen", index, trigger, at: time)
        update(index, with: entry, trigger: trigger, at: time)
    }

    private mutating func update(_ index: Int, with entry: FolderEntry, trigger: Trigger, at time: Date) {
        if files[index].isGone {
            files[index].isGone = false
            files[index].unchangedSince = time
            log("reappeared", index, trigger, at: time)
        }
        let previous = files[index].version
        files[index].version = entry.version
        files[index].name = entry.name
        files[index].nameKey = nameKey(entry.name)
        files[index].kind = entry.kind

        if entry.version != previous {
            files[index].unchangedSince = time
            files[index].openFailureLogged = false
            files[index].nextAttempt = nil
        }
        if entry.version.inode != previous.inode, files[index].checksum != nil {
            rehashesImpossible += files[index].rehashesDue.count
            files[index].rehashesDue = []
            files[index].checksum = nil
            replacedAfterReady += 1
            log("replaced", index, trigger, at: time)
        }

        if entry.isPlaceholder, !files[index].isPlaceholder {
            files[index].isPlaceholder = true
            files[index].downloadRequested = false
            files[index].nextAttempt = nil
            if files[index].firstReady == nil { files[index].downloads.append(Period(start: time)) }
            log("placeholder", index, trigger, at: time)
        } else if !entry.isPlaceholder, files[index].isPlaceholder {
            files[index].isPlaceholder = false
            files[index].unchangedSince = time
            if let last = files[index].downloads.indices.last, files[index].downloads[last].end == nil {
                files[index].downloads[last].end = time
            }
        }
        // The clock may have been set back.
        files[index].unchangedSince = min(files[index].unchangedSince, time)
    }

    private mutating func markGone(_ index: Int, trigger: Trigger, at time: Date) {
        files[index].isGone = true
        rehashesImpossible += files[index].rehashesDue.count
        files[index].rehashesDue = []
        log("disappeared", index, trigger, at: time)
    }

    // MARK: Downloads and reads

    /// Placeholders whose download should be requested now. The caller reports back.
    mutating func downloadsToRequest(at time: Date) -> [(file: Int, name: String)] {
        files.indices.compactMap { index in
            let file = files[index]
            guard file.isPlaceholder, file.stillNeedsContent, !file.downloadRequested,
                  file.nextAttempt ?? time <= time, let name = file.name else { return nil }
            files[index].downloadRequested = true
            return (file.number, name)
        }
    }

    mutating func downloadRequestFinished(file number: Int, error: String?, trigger: Trigger, at time: Date) {
        let index = number - 1
        guard let error else {
            files[index].lastFailure = nil
            return log("download requested", index, trigger, at: time)
        }
        files[index].downloadRequested = false
        files[index].nextAttempt = time + 60
        logFailure("download request failed: \(error)", index, trigger, at: time)
    }

    /// Reads that should start now. Each file is read only once at a time.
    mutating func readsToStart(at time: Date) -> [ReadRequest] {
        files.indices.compactMap { index in
            let file = files[index]
            guard !file.isGone, !file.isPlaceholder, !file.isBeingRead,
                  file.nextAttempt ?? time <= time, let name = file.name else { return nil }
            let purpose: ReadRequest.Purpose
            if file.checksum == nil {
                guard time.timeIntervalSince(file.unchangedSince) >= Self.quietTime else { return nil }
                purpose = .firstRead
            } else {
                guard let due = file.rehashesDue.first, due <= time else { return nil }
                purpose = .rehash
            }
            files[index].isBeingRead = true
            return ReadRequest(
                file: file.number, name: name, kind: file.kind, version: file.version, purpose: purpose
            )
        }
    }

    mutating func readFinished(_ request: ReadRequest, _ outcome: ReadOutcome, at time: Date) {
        let index = request.file - 1
        files[index].isBeingRead = false
        // The file may have moved on while it was read. Then this result says nothing about it.
        guard !files[index].isGone, files[index].version.inode == request.version.inode,
              (files[index].checksum == nil) == (request.purpose == .firstRead),
              request.purpose == .rehash || files[index].version == request.version
        else { return }

        switch outcome {
        case .checksum(let checksum):
            files[index].lastFailure = nil
            files[index].nextAttempt = nil
            if request.purpose == .firstRead {
                files[index].checksum = checksum
                files[index].firstReady = files[index].firstReady ?? time
                files[index].rehashesDue = Self.rehashDelays.map { time + $0 }
                log("ready", index, .timer, at: time)
            } else {
                files[index].rehashesDue.removeFirst()
                if checksum == files[index].checksum {
                    rehashesOK += 1
                    log("rehash ok", index, .timer, at: time)
                } else {
                    incompleteReads += 1
                    files[index].checksum = checksum
                    log("INCOMPLETE READ", index, .timer, at: time)
                }
            }
        case .changedMeanwhile, .notOnThisMac:
            files[index].nextAttempt = time + 1
        case .doesNotOpen:
            files[index].nextAttempt = time + Self.quietTime
            if !files[index].openFailureLogged {
                files[index].openFailureLogged = true
                log("does not open yet", index, .timer, at: time)
            }
        case .failed(let code):
            files[index].nextAttempt = time + 30
            logFailure("read failed: \(code)", index, .timer, at: time)
        }
    }

    // MARK: Helpers

    private mutating func log(_ event: String, _ index: Int, _ trigger: Trigger, at time: Date) {
        let file = files[index]
        lines.append(LogLine(
            time: time, file: file.number, kind: file.kind, size: file.version.size,
            event: event, trigger: trigger
        ))
    }

    /// Logs the same failure of a file only once in a row.
    private mutating func logFailure(_ event: String, _ index: Int, _ trigger: Trigger, at time: Date) {
        guard files[index].lastFailure != event else { return }
        files[index].lastFailure = event
        problems += 1
        log(event, index, trigger, at: time)
    }

    private func nameKey(_ name: String) -> String {
        SHA256.hash(data: Data((salt + name.precomposedStringWithCanonicalMapping).utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func matches(_ entry: FolderEntry, _ inode: UInt64, _ key: String) -> Bool {
        entry.version.inode == inode || nameKey(entry.name) == key
    }

    private func isAlreadyThere(_ entry: FolderEntry) -> Bool {
        alreadyThere?.contains { matches(entry, $0.inode, $0.nameKey) } ?? false
    }

    private func isKnown(_ entry: FolderEntry) -> Bool {
        isAlreadyThere(entry) || files.contains { file in
            file.version.inode == entry.version.inode || (!file.isGone && file.nameKey == nameKey(entry.name))
        }
    }
}
