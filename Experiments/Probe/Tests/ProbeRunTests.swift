import Foundation
import Testing

/// Plays events into a `ProbeRun` with an invented clock and invented files.
private struct Scenario {
    var run = ProbeRun(number: 1, folderID: 1, at: Scenario.time(0))
    var entries: [FolderEntry] = []

    static func time(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 1_000_000 + seconds) }

    init(existing: [FolderEntry] = []) {
        entries = existing
        run.startWatching(at: Self.time(0))
        scan(0, .launch)
    }

    static func entry(_ name: String, inode: UInt64, size: Int64 = 100, modified: Int64 = 1, placeholder: Bool = false) -> FolderEntry {
        FolderEntry(
            name: name, kind: .pdf,
            version: FileVersion(inode: inode, size: size, modifiedNanoseconds: modified), isPlaceholder: placeholder
        )
    }

    private func listing(_ at: Double) -> Listing {
        Listing(started: Self.time(at), finished: Self.time(at), entries: entries, otherItems: 0)
    }

    mutating func scan(_ at: Double, _ trigger: Trigger) { run.scan(listing(at), trigger: trigger) }

    /// The probe's look every second, from one time to another.
    mutating func follow(_ from: Int, _ to: Int) {
        for second in from...to { run.follow(listing(Double(second))) }
    }

    /// Starts all due reads and answers each at once.
    @discardableResult
    mutating func read(_ at: Double, _ outcome: ReadOutcome = .checksum("a")) -> [ReadRequest] {
        let requests = run.readsToStart(at: Self.time(at))
        for request in requests { run.readFinished(request, outcome, at: Self.time(at)) }
        return requests
    }

    var events: [String] { run.lines.filter { $0.file != nil }.map(\.event) }

    func value(_ label: String) -> String? {
        run.summary(version: "1").components(separatedBy: " | ")
            .first { $0.hasPrefix(label + " ") }.map { String($0.dropFirst(label.count + 1)) }
    }

    func times(_ number: Int = 1) -> FileTimes { run.times(of: run.files[number - 1]) }
}

struct ProbeRunTests {
    @Test func localFileBecomesReadyAndIsHashedTwiceMore() {
        var s = Scenario()
        s.follow(1, 10)
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(11, .event)
        #expect(s.read(15.9).isEmpty)
        #expect(s.read(16).map(\.purpose) == [.firstRead])
        #expect(s.read(75).isEmpty)
        #expect(s.read(76).map(\.purpose) == [.rehash])
        #expect(s.read(615).isEmpty)
        #expect(s.read(616).map(\.purpose) == [.rehash])
        #expect(s.read(9999).isEmpty)
        #expect(s.events == ["seen", "ready", "rehash ok", "rehash ok"])
        #expect(s.value("files ready") == "1")
        #expect(s.value("ready within 2 min including download") == "1")
        #expect(s.value("first seen by") == "launch 0, wake 0, event 1, timer 0")
    }

    @Test func aFileThatNoTriggerFoundIsReportedAndTimedFromItsArrival() {
        var s = Scenario()
        s.follow(1, 10)
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.follow(11, 299)
        #expect(s.run.files.isEmpty)
        #expect(s.value("arrived but not seen yet") == "1")
        s.scan(300, .timer)
        #expect(s.value("arrived but not seen yet") == "0")
        #expect(s.times().untilSeen == 290)
        s.read(305)
        #expect(s.value("files ready") == "1")
        #expect(s.value("ready within 2 min including download") == "0")
        #expect(s.value("longest arrival to first seen") == "290 s")
    }

    @Test func afterSleepTheClockStartsAtWake() {
        var s = Scenario()
        s.follow(1, 10)
        s.run.macFallsAsleep(at: Scenario.time(11))
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.run.macWakesUp(at: Scenario.time(5000))
        s.scan(5003, .wake)
        #expect(s.times().untilSeen == 4)  // One second awake after the last look, three after waking.
        #expect(s.times().waitedForLaunchOrWake)
        #expect(s.value("longest launch or wake to first seen") == "4 s")
        #expect(s.value("longest arrival to first seen") == "none")
    }

    @Test func timeBeforeSleepStillCounts() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.follow(1, 200)
        s.run.macFallsAsleep(at: Scenario.time(200))
        s.run.macWakesUp(at: Scenario.time(5000))
        s.scan(5001, .wake)
        #expect(s.times().untilSeen == 201)
    }

    @Test func aRunContinuesAfterRelaunchWithoutFileNames() throws {
        var s = Scenario()
        s.follow(1, 10)
        s.entries = [Scenario.entry("secret name.pdf", inode: 10)]
        s.scan(11, .event)
        s.read(16)
        s.run.stopWatching(at: Scenario.time(20))

        let data = try JSONEncoder().encode(s.run)
        #expect(!String(decoding: data, as: UTF8.self).contains("secret"))
        s.run = try JSONDecoder().decode(ProbeRun.self, from: data)

        s.entries.append(Scenario.entry("b.pdf", inode: 11))
        s.run.startWatching(at: Scenario.time(1000))
        s.scan(1002, .launch)
        #expect(s.run.files.count == 2)
        #expect(s.run.files[1].firstSeenBy == .launch)
        #expect(s.times(2).waitedForLaunchOrWake)
        #expect(s.times(2).untilSeen < 13)
        // Both overdue checks of the first file still take place.
        s.read(1002); s.read(1003)
        #expect(s.value("rehash ok") == "2")
        #expect(s.value("rehash still due") == "0")
    }

    @Test func afterACrashTheClosedTimeDoesNotCount() throws {
        var s = Scenario()
        s.follow(1, 10)
        s.run.signOfLife(at: Scenario.time(10))
        s.run = try JSONDecoder().decode(ProbeRun.self, from: JSONEncoder().encode(s.run))
        s.run.resumeAfterLaunch()
        s.run.signOfLife(at: Scenario.time(2999))
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.run.startWatching(at: Scenario.time(3000))
        s.scan(3001, .launch)
        #expect(s.times().untilSeen == 1)
    }

    @Test func aSlowDownloadIsNotASlowScan() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10, placeholder: true)]
        s.scan(1, .event)
        #expect(s.run.downloadsToRequest(at: Scenario.time(1)).map(\.file) == [1])
        #expect(s.run.downloadsToRequest(at: Scenario.time(2)).isEmpty)
        s.run.downloadRequestFinished(file: 1, error: nil, trigger: .event, at: Scenario.time(1))
        s.follow(2, 400)
        #expect(s.read(400).isEmpty)
        #expect(s.value("waiting for download") == "1")
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.follow(401, 401)
        #expect(s.read(405).isEmpty)
        s.read(406)
        #expect(s.events == ["seen", "placeholder", "download requested", "ready"])
        #expect(s.times().download == 400)
        #expect(s.times().localCheck == 5)
        #expect(s.value("longest first seen to ready") == "405 s")
        #expect(s.value("ready within 2 min including download") == "0")
        #expect(s.value("ready within 2 min without download") == "1")
    }

    @Test func contentThatIsTakenAwayAgainCountsAsDownload() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        s.entries = [Scenario.entry("a.pdf", inode: 10, placeholder: true)]
        s.follow(3, 202)
        #expect(s.times().download == nil)
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.follow(203, 203)
        s.read(208)
        #expect(s.times().download == 200)
        #expect(s.times().localCheck == 7)
        // After the file was ready, its first times stay as they are.
        s.entries = [Scenario.entry("a.pdf", inode: 10, placeholder: true)]
        s.follow(300, 400)
        #expect(s.times().download == 200)
    }

    @Test func aFailedDownloadRequestIsRepeatedLater() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10, placeholder: true)]
        s.scan(1, .event)
        for at in [1.0, 61] {
            #expect(s.run.downloadsToRequest(at: Scenario.time(at)).count == 1)
            s.run.downloadRequestFinished(file: 1, error: "E 1", trigger: .timer, at: Scenario.time(at))
        }
        #expect(s.run.downloadsToRequest(at: Scenario.time(62)).isEmpty)
        #expect(s.value("problems") == "1")
    }

    @Test func writingRestartsTheQuietTime() {
        var s = Scenario()
        for second in 1...20 {
            s.entries = [Scenario.entry("a.pdf", inode: 10, size: Int64(second))]
            s.scan(Double(second), .event)
            #expect(s.read(Double(second)).isEmpty)
        }
        #expect(s.read(25).count == 1)
        #expect(s.run.files.count == 1)
    }

    @Test func differentContentInTheSameFileIsAnIncompleteRead() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        s.read(6)
        s.entries = [Scenario.entry("a.pdf", inode: 10, size: 200)]
        s.follow(30, 66)
        s.read(66, .checksum("b"))
        s.read(606, .checksum("b"))
        #expect(s.events == ["seen", "ready", "INCOMPLETE READ", "rehash ok"])
        #expect(s.value("incomplete reads") == "1")
    }

    @Test func aReplacedFileIsNeitherANewFileNorAnIncompleteRead() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        s.read(6)
        let late = s.run.readsToStart(at: Scenario.time(66))
        s.entries = [Scenario.entry("a.pdf", inode: 11)]
        s.scan(67, .event)
        // The read of the old file ends after the replacement.
        s.run.readFinished(late[0], .checksum("b"), at: Scenario.time(68))
        s.read(72, .checksum("b"))
        #expect(s.events == ["seen", "ready", "replaced", "ready"])
        #expect(s.value("files seen") == "1")
        #expect(s.value("incomplete reads") == "0")
        #expect(s.value("replaced after ready") == "1")
        #expect(s.value("rehash not possible") == "2")
        #expect(s.value("rehash still due") == "2")
    }

    @Test func aRenamedFileStaysTheSameFile() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        s.entries = [Scenario.entry("b.pdf", inode: 10)]
        s.scan(3, .event)
        #expect(s.read(6).map(\.name) == ["b.pdf"])
        #expect(s.events == ["seen", "ready"])
    }

    @Test func aFileThatDisappearsLeavesNoOpenChecks() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10), Scenario.entry("b.pdf", inode: 11)]
        s.scan(1, .event)
        s.entries.removeLast()
        s.scan(3, .event)
        s.read(6)
        s.entries = []
        s.scan(10, .event)
        #expect(s.read(5000).isEmpty)
        #expect(s.value("files seen") == "2")
        #expect(s.value("files ready") == "1")
        #expect(s.value("disappeared before ready") == "1")
        #expect(s.value("rehash not possible") == "2")
        // A new file may use the old name.
        s.entries = [Scenario.entry("a.pdf", inode: 12)]
        s.scan(20, .event)
        #expect(s.run.files.count == 3)
    }

    @Test func aFileIsReadOnlyOnceAtATime() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        let first = s.run.readsToStart(at: Scenario.time(6))
        s.scan(7, .event)
        s.scan(8, .timer)
        #expect(first.count == 1)
        #expect(s.run.readsToStart(at: Scenario.time(20)).isEmpty)
        s.run.readFinished(first[0], .checksum("a"), at: Scenario.time(21))
        #expect(s.events == ["seen", "ready"])
    }

    @Test func filesFromBeforeTheRunAreNotCounted() {
        var s = Scenario(existing: [Scenario.entry("old.pdf", inode: 1)])
        s.scan(5, .event)
        #expect(s.run.files.isEmpty)
        #expect(s.value("already there at start") == "1")
        // Once it is gone, its name is free for a new scan.
        s.entries = []
        s.scan(6, .event)
        s.entries = [Scenario.entry("old.pdf", inode: 2)]
        s.scan(7, .event)
        #expect(s.run.files.count == 1)
    }

    @Test func anEvictedFileIsNotReadButStaysReady() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        s.read(6)
        s.entries = [Scenario.entry("a.pdf", inode: 10, placeholder: true)]
        s.follow(30, 30)
        #expect(s.read(100).isEmpty)
        #expect(s.run.downloadsToRequest(at: Scenario.time(100)).count == 1)
        #expect(s.value("files ready") == "1")
        #expect(s.value("rehash still due") == "2")
    }

    @Test func aFileThatDoesNotOpenIsLoggedOnceAndTriedAgain() {
        var s = Scenario()
        s.entries = [Scenario.entry("a.pdf", inode: 10)]
        s.scan(1, .event)
        #expect(s.read(6, .doesNotOpen).count == 1)
        #expect(s.read(7).isEmpty)
        #expect(s.read(11, .doesNotOpen).count == 1)
        #expect(s.events == ["seen", "does not open yet"])
        #expect(s.value("on the Mac but not ready") == "1")
    }

    @Test func theSummaryIsTheLastLineOfTheReport() {
        var s = Scenario()
        s.entries = [Scenario.entry("private.pdf", inode: 10)]
        s.scan(1, .event)
        let report = s.run.report(version: "2")
        #expect(report.split(separator: "\n").last.map(String.init) == s.run.summary(version: "2"))
        #expect(!report.contains("private"))
        #expect(report.contains("\t#1\tpdf\t100\tseen\tevent\n"))
    }
}
