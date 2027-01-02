import Foundation
import Synchronization
import Testing
@testable import OpenDMSCore

/// An inbox in memory, a clock that the test moves, and a probe that the test decides about.
private final class Inbox: ReadabilityProbe {
    static let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
    let url = URL(filePath: "/iCloud/library/_Inbox", directoryHint: .isDirectory)
    let files: FakeFileStore
    private let time = Mutex((now: Inbox.start, uptime: 0.0))
    private let state = Mutex((unopenable: Set<String>(), opened: [String]()))
    private let whileOpening: @Sendable (Inbox) async throws -> Void
    private let scanner = Mutex<InboxScanner?>(nil)

    /// - Parameter patience: Long, so that a busy Mac changes nothing.
    init(patience: Duration = .seconds(60), whileOpening: @escaping @Sendable (Inbox) async throws -> Void = { _ in }) {
        files = FakeFileStore(folders: url)
        self.whileOpening = whileOpening
        scanner.withLock {
            $0 = InboxScanner(
                files: files, probe: self, clock: { self.now }, uptime: { self.time.withLock { $0.uptime } },
                patience: patience)
        }
    }

    var now: Date { time.withLock { $0.now } }
    /// The names of all files that the scanner tried to open, in order.
    var opened: [String] { state.withLock { $0.opened } }

    subscript(_ name: String) -> URL { url.appending(path: name) }
    func wait(_ seconds: TimeInterval) {
        time.withLock {
            $0.now += seconds
            $0.uptime += seconds
        }
    }
    /// The Mac sleeps, or somebody sets the clock.
    func jump(_ seconds: TimeInterval) { time.withLock { $0.now += seconds } }
    func setOpens(_ opens: Bool, _ name: String) {
        state.withLock { if opens { $0.unopenable.remove(name) } else { $0.unopenable.insert(name) } }
    }

    func opens(_ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void) async throws -> Bool {
        state.withLock { $0.opened.append(url.lastPathComponent) }
        try await whileOpening(self)
        return state.withLock { !$0.unopenable.contains(url.lastPathComponent) }
    }

    func result() async throws -> ScanResult { try await scanner.withLock { $0! }.scan(url) }
    func scan() async throws -> Names { Names(try await result(), since: Inbox.start) }
}

/// A scan result with names instead of entries, and with seconds since the start.
private struct Names: Equatable {
    var ready: [String] = [], waiting: [String] = [], unsettled: [String] = []
    var damaged: [String] = [], unsupported: [String] = [], unreadable: [String] = []
    var next: TimeInterval?
}

private extension Names {
    init(_ result: ScanResult, since start: Date) {
        func names(_ entries: [FileEntry]) -> [String] { entries.map { $0.url.lastPathComponent } }
        self.init(
            ready: names(result.ready), waiting: names(result.waitingForICloud), unsettled: names(result.unsettled),
            damaged: names(result.damaged), unsupported: names(result.unsupported),
            unreadable: result.unreadable.map(\.lastPathComponent), next: result.nextCheck?.timeIntervalSince(start))
    }
}

// MARK: Complete files

@Test func aFileIsReadyOnceItHeldStillForFiveSeconds() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 5))
    inbox.wait(4.9)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 5))
    #expect(inbox.opened.isEmpty)
    inbox.wait(0.1)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"]))
}

@Test func aGrowingFileIsNotReady() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    for second in stride(from: 0.0, to: 40, by: 4) {
        inbox.files.grow(inbox["a.pdf"], modified: inbox.now)
        #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: second + 5))
        inbox.wait(4)
    }
    // The last growth was seen 4 seconds ago.
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 41))
    #expect(inbox.opened.isEmpty)
    inbox.wait(1)
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

/// Size and date each count on their own, and so does another file with the same name.
@Test func everyChangeStartsTheFiveSecondsAgain() async throws {
    let date = Date(timeIntervalSinceReferenceDate: 0)
    let changes: [@Sendable (Inbox) -> Void] = [
        { $0.files.grow($0["a.pdf"], modified: date) },
        { $0.files.grow($0["a.pdf"], by: "", modified: date + 0.001) },
        { $0.files.addFile($0["a.pdf"], modified: date) },
    ]
    for change in changes {
        let inbox = Inbox()
        inbox.files.addFile(inbox["a.pdf"], modified: date)
        _ = try await inbox.scan()
        inbox.wait(5)
        #expect(try await inbox.scan().ready == ["a.pdf"])
        change(inbox)
        #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 10))
        inbox.wait(5)
        #expect(try await inbox.scan().ready == ["a.pdf"])
    }
}

/// Files can stay in the inbox for weeks. They must not be read again with every scan.
@Test func aReadyFileIsOpenedOnlyOnce() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    for _ in 0..<5 {
        _ = try await inbox.scan()
        inbox.wait(600)
    }
    #expect(try await inbox.scan().ready == ["a.pdf"])
    #expect(inbox.opened == ["a.pdf"])
}

@Test func aFileThatChangesWhileItIsOpenedIsNotReady() async throws {
    let inbox = Inbox { $0.files.grow($0["a.pdf"], modified: $0.now) }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 10))
    #expect(try await inbox.scan().ready.isEmpty)
}

@Test func aFileThatDisappearsWhileItIsOpenedIsLeftOut() async throws {
    let inbox = Inbox { $0.files.takeAway($0["a.pdf"]) }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan() == Names())
}

/// A file event can start a scan while another one still reads a large file.
@Test func scansCanOverlap() async throws {
    let inner = Mutex<Names?>(nil)
    let inbox = Inbox { inbox in
        guard inbox.opened.count == 1 else { return }
        inbox.files.grow(inbox["a.pdf"], modified: inbox.now)
        let names = try await inbox.scan()
        inner.withLock { $0 = names }
    }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.files.addFile(inbox["b.pdf"])
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf", "b.pdf"], next: 10))
    #expect(inner.withLock { $0 } == Names(unsettled: ["a.pdf", "b.pdf"], next: 10))
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf", "b.pdf"])
}

/// Holds back everybody who waits, until it is opened. It opens by itself after 10 seconds, so
/// that a mistake makes a test fail and not hang.
private final class Gate: Sendable {
    private let state = Mutex((isOpen: false, visitors: 0))
    var isOpen: Bool { state.withLock { $0.isOpen } }
    var visitors: Int { state.withLock { $0.visitors } }
    func open() { state.withLock { $0.isOpen = true } }

    func wait() async {
        state.withLock { $0.visitors += 1 }
        for _ in 0..<1000 where !isOpen { try? await Task.sleep(for: .milliseconds(10)) }
        open()
    }
}

/// The file was still being written a moment ago, and the outer scan does not know.
@Test func aFileThatChangedDuringTheScanIsNotOpened() async throws {
    let inbox = Inbox { inbox in
        guard inbox.opened == ["a.pdf"] else { return }
        inbox.files.grow(inbox["z.pdf"], modified: inbox.now)
        _ = try await inbox.scan()
    }
    for name in ["a.pdf", "z.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"], unsettled: ["z.pdf"], next: 10))
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"], unsettled: ["z.pdf"], next: 10))
    #expect(inbox.opened == ["a.pdf"])
}

/// Also if the clock is set back, and also if no other scan notices it.
@Test(arguments: [3600.0, -3600], [true, false])
func afterSleepDuringTheScanTheFiveSecondsStartAgain(seconds: TimeInterval, hasInnerScan: Bool) async throws {
    let inbox = Inbox { inbox in
        guard inbox.opened == ["a.pdf"] else { return }
        inbox.jump(seconds)
        if hasInnerScan { _ = try await inbox.scan() }
    }
    for name in ["a.pdf", "z.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan().ready.isEmpty)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf", "z.pdf"], next: seconds + 10))
    #expect(inbox.opened == ["a.pdf"])
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf", "z.pdf"])
}

/// Another process can hold a file for as long as it likes.
@Test func aFileThatCannotBeOpenedYetHoldsUpNoOther() async throws {
    let gate = Gate()
    let inbox = Inbox(patience: .milliseconds(200)) { if $0.opened.last == "held.pdf" { await gate.wait() } }
    for name in ["a.pdf", "held.pdf", "z.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    // The next scan reads what this one had no time for. On a busy Mac, it can take some more.
    for _ in 0..<100 where try await inbox.scan().ready.count < 2 || gate.visitors == 0 {}
    #expect(try await inbox.scan() == Names(ready: ["a.pdf", "z.pdf"], unsettled: ["held.pdf"], next: 10))
    #expect(gate.visitors == 1 && !gate.isOpen)
    // Not opened a second time while the first attempt still runs, whatever happens to the file.
    inbox.files.addFile(inbox["held.pdf"], "another one")
    _ = try await inbox.scan()
    inbox.wait(200)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf", "z.pdf"], unsettled: ["held.pdf"], next: 210))
    #expect(gate.visitors == 1 && !gate.isOpen)

    // The late answer is about the old file, so the new one is opened again.
    gate.open()
    for _ in 0..<500 where try await inbox.scan().ready.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(try await inbox.scan().ready == ["a.pdf", "held.pdf", "z.pdf"])
    #expect(inbox.opened.count { $0 == "held.pdf" } == 2)
}

/// The time that a scan waits does not add up.
@Test func aScanWaitsOnlyOnceForAllHeldFiles() async throws {
    let gate = Gate(), inbox = Inbox(patience: .milliseconds(100)) { _ in await gate.wait() }
    for name in ["a.pdf", "b.pdf", "c.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    // Two files had no turn, so the next scan can begin at once.
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf", "b.pdf", "c.pdf"], next: 5))
    #expect(gate.visitors <= 1)
    var scans = 1
    while gate.visitors < 3, scans < 50 {
        #expect(try await inbox.scan().unsettled == ["a.pdf", "b.pdf", "c.pdf"])
        scans += 1
        // On a busy Mac it can be fewer, but never more than one new file for each scan.
        #expect(gate.visitors <= scans)
    }
    #expect(gate.visitors == 3 && !gate.isOpen)
    // All were asked. Scanning at once would only be a busy loop.
    #expect(try await inbox.scan().next == 10)
    gate.open()
}

/// Files that were asked before can wait. Otherwise many of them would make one scan follow the
/// other without a pause.
@Test func onlyFilesThatWereNeverAskedAreUrgent() async throws {
    let gate = Gate(), isSlow = Mutex(false)
    let inbox = Inbox(patience: .milliseconds(100)) { _ in
        if isSlow.withLock({ $0 }) { await gate.wait() }
        throw FileStoreError.notLocal
    }
    for name in ["a.pdf", "b.pdf", "c.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    var scans = 0
    while Set(inbox.opened).count < 3, scans < 50 {
        _ = try await inbox.scan()
        scans += 1
    }
    try #require(Set(inbox.opened).count == 3)
    // Now there is only time for one of them.
    isSlow.withLock { $0 = true }
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf", "b.pdf", "c.pdf"], next: 10))
    #expect(gate.visitors <= 1 && !gate.isOpen)
    gate.open()
}

/// The time for looking at a slow folder does not count, or no file would ever have its turn.
@Test func aFolderThatIsSlowerThanThePatienceStillGetsItsFilesOpened() async throws {
    let inbox = Inbox(patience: .milliseconds(50))
    // Real time, unlike that of the clock.
    inbox.files.beforeCalls { if $0.call == .names { Thread.sleep(forTimeInterval: 0.1) } }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    // On a busy Mac, the answer can come late.
    var scans = 0
    while try await inbox.scan().ready.isEmpty, scans < 20 { scans += 1 }
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

/// Every attempt with a held file ends some time and could begin again. The others come first.
@Test func manyHeldFilesNeverKeepAnotherOneOut() async throws {
    let inbox = Inbox(patience: .milliseconds(50)) { inbox in
        guard inbox.opened.last != "z.pdf" else { return }
        try await Task.sleep(for: .milliseconds(120))
        throw FileStoreError.notLocal
    }
    for name in ["a.pdf", "b.pdf", "c.pdf", "d.pdf", "e.pdf", "f.pdf", "z.pdf"] { inbox.files.addFile(inbox[name]) }
    _ = try await inbox.scan()
    inbox.wait(5)
    var scans = 0
    while try await inbox.scan().ready.isEmpty, scans < 30 { scans += 1 }
    #expect(try await inbox.scan().ready == ["z.pdf"])
}

/// Otherwise the engine would scan again and again without a pause.
@Test func theNextCheckIsNeverStuckInThePast() async throws {
    let isHeld = Mutex(false)
    let inbox = Inbox { _ in if isHeld.withLock({ $0 }) { throw FileStoreError.notLocal } }
    inbox.files.addFile(inbox["a.pdf"])
    inbox.setOpens(false, "a.pdf")
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan().next == 125)
    isHeld.withLock { $0 = true }
    inbox.wait(125)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 135))
    isHeld.withLock { $0 = false }
    #expect(try await inbox.scan() == Names(damaged: ["a.pdf"], next: 730))
    isHeld.withLock { $0 = true }
    inbox.wait(700)
    #expect(try await inbox.scan() == Names(damaged: ["a.pdf"], next: 835))
}

/// A slow disk or network, which has nothing to do with sleep.
@Test func aSlowListingIsNoJump() async throws {
    let inbox = Inbox(), listings = Mutex(0)
    inbox.files.beforeCalls { [unowned inbox] record in
        guard record.call == .names else { return }
        let isSlow = listings.withLock { $0 += 1; return $0.isMultiple(of: 2) }
        if isSlow { inbox.wait(3) }
    }
    inbox.files.addFile(inbox["a.pdf"])
    for _ in 0..<2 {
        _ = try await inbox.scan()
        inbox.wait(2)
    }
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

/// The five seconds begin when the file was seen, not when the scan began.
@Test func aSlowListingDoesNotCountAsHoldingStill() async throws {
    let inbox = Inbox(), isSlow = Mutex(true)
    inbox.files.beforeCalls { [unowned inbox] record in
        if record.call == .names, isSlow.withLock({ $0 }) { inbox.wait(4) }
    }
    inbox.files.addFile(inbox["a.pdf"])
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 9))
    isSlow.withLock { $0 = false }
    inbox.wait(1)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 9))
    inbox.wait(4)
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

/// A large file can take longer than a scan waits.
@Test func aLateAnswerIsNotLost() async throws {
    let gate = Gate()
    let inbox = Inbox(patience: .milliseconds(50)) { _ in await gate.wait() }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 10))
    #expect(!gate.isOpen)
    gate.open()
    for _ in 0..<500 where try await inbox.scan().ready.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(try await inbox.scan().ready == ["a.pdf"])
    #expect(inbox.opened == ["a.pdf"])
}

/// Nobody has looked into the file, so nothing is known about its content.
@Test func aFileOutOfReachIsNeverDamaged() async throws {
    let isHeld = Mutex(true)
    let inbox = Inbox { _ in if isHeld.withLock({ $0 }) { throw FileStoreError.notLocal } }
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    for minute in 0..<10 {
        inbox.wait(60)
        #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: Double(minute) * 60 + 65))
    }
    isHeld.withLock { $0 = false }
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

@Test func aDisappearedFileIsForgotten() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.files.takeAway(inbox["a.pdf"])
    inbox.wait(5)
    #expect(try await inbox.scan() == Names())
    // The same name later is a new file.
    inbox.files.addFile(inbox["a.pdf"])
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 10))
}

/// Otherwise a file would wait until the clock has caught up again.
@Test func aClockThatIsSetBackDelaysNothingForLong() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.files.addFile(inbox["b.pdf"], isLocal: false)
    inbox.files.addFile(inbox["c.pdf"])
    inbox.setOpens(false, "c.pdf")
    _ = try await inbox.scan()
    inbox.wait(5)
    _ = try await inbox.scan()
    inbox.jump(-86_400)
    #expect(try await inbox.scan().unsettled == ["c.pdf"])
    #expect(inbox.files.requestedDownloads.count == 2)
    inbox.wait(5)
    _ = try await inbox.scan()
    inbox.wait(120)
    #expect(try await inbox.scan().damaged == ["c.pdf"])
    // Also the time until a damaged file is read again.
    inbox.jump(-86_400)
    inbox.setOpens(true, "c.pdf")
    #expect(try await inbox.scan().ready == ["a.pdf", "c.pdf"])
}

/// Nothing changes while the Mac sleeps, and right after it, an interrupted copy has not gone on.
@Test func afterSleepOrAClockJumpTheFiveSecondsStartAgain() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf"])
    inbox.files.addFile(inbox["b.pdf"])
    _ = try await inbox.scan()
    inbox.wait(3)
    inbox.jump(3600)
    // It must not matter that the first look after the sleep fails.
    inbox.files.fail(.names, with: .accessLost, times: 1)
    await #expect(throws: FileStoreError.accessLost) { try await inbox.scan() }
    // What was already opened stays ready.
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"], unsettled: ["b.pdf"], next: 3613))
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf", "b.pdf"])
    #expect(inbox.opened == ["a.pdf", "b.pdf"])
}

/// Two minutes of sleep are no reason to give a file up.
@Test func afterSleepTheTwoMinutesStartAgain() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.setOpens(false, "a.pdf")
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan().next == 125)
    inbox.jump(1000)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 1010))
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 1130))
}

// MARK: Placeholders

@Test func aPlaceholderIsRequestedOncePerHourAndNeverOpened() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    for minute in 0..<60 {
        let result = try await inbox.scan()
        #expect(result.waiting == ["a.pdf"] && result.ready.isEmpty && result.unsettled.isEmpty, "minute \(minute)")
        inbox.wait(60)
    }
    #expect(inbox.files.requestedDownloads == ["/iCloud/library/_Inbox/a.pdf"])
    _ = try await inbox.scan()
    #expect(inbox.files.requestedDownloads.count == 2)
    #expect(inbox.opened.isEmpty)
    #expect(!inbox.files.calls.contains { $0.call == .sha256 || $0.call == .move })
}

/// No source promises an event when a download is finished, so the next look comes soon, and
/// less often after a long time.
@Test func aWaitingDownloadIsLookedAfter() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    #expect(try await inbox.scan().next == 10)
    inbox.wait(300)
    #expect(try await inbox.scan().next == 330)
    inbox.wait(3300)
    #expect(try await inbox.scan().next == 3660)
}

/// iCloud keeps size, date and file ID, so only the flag tells that the content is new.
@Test func aFinishedDownloadHasToHoldStillAsWell() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    _ = try await inbox.scan()
    inbox.wait(60)
    inbox.files.setLocal(true, inbox["a.pdf"])
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 65))
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf"])

    inbox.files.setLocal(false, inbox["a.pdf"])
    #expect(try await inbox.scan().waiting == ["a.pdf"])
}

/// What is requested is the content of one file, not a name.
@Test func aNewPlaceholderIsRequestedAtOnce() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    _ = try await inbox.scan()
    #expect(inbox.files.requestedDownloads.count == 1)
    // Downloaded, then evicted.
    inbox.files.setLocal(true, inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.files.setLocal(false, inbox["a.pdf"])
    _ = try await inbox.scan()
    _ = try await inbox.scan()
    #expect(inbox.files.requestedDownloads.count == 2)
    // Replaced by another placeholder.
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    _ = try await inbox.scan()
    _ = try await inbox.scan()
    #expect(inbox.files.requestedDownloads.count == 3)
}

@Test func aFailedRequestIsRepeatedAfterAMinute() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"], isLocal: false)
    inbox.files.fail(.requestDownload, with: .other(EIO), times: 1)
    for _ in 0..<4 {
        #expect(try await inbox.scan().waiting == ["a.pdf"])
        inbox.wait(20)
    }
    #expect(inbox.files.requestedDownloads.count == 2)
}

@Test func aFolderThatIsOnlyInICloudIsRequested() async throws {
    let inbox = Inbox(), library = URL(filePath: "/iCloud/library")
    for folder in [library, inbox.url] {
        inbox.files.setLocal(false, folder)
        for _ in 0..<2 { await #expect(throws: FileStoreError.notLocal) { try await inbox.scan() } }
        inbox.files.setLocal(true, folder)
    }
    #expect(inbox.files.requestedDownloads == ["/iCloud/library", "/iCloud/library/_Inbox"])
}

// MARK: Files that do not open

@Test func aFileThatDoesNotOpenIsDamagedAfterTwoMinutes() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.setOpens(false, "a.pdf")
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 125))
    inbox.wait(119)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 125))
    inbox.wait(1)
    #expect(try await inbox.scan() == Names(damaged: ["a.pdf"], next: 725))
}

@Test func aDamagedFileIsReadAgainEveryTenMinutes() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.setOpens(false, "a.pdf")
    for seconds in [5.0, 120, 0] {
        _ = try await inbox.scan()
        inbox.wait(seconds)
    }
    #expect(inbox.opened.count == 2)
    inbox.wait(599)
    #expect(try await inbox.scan() == Names(damaged: ["a.pdf"], next: 725))
    #expect(inbox.opened.count == 2)
    inbox.wait(1)
    #expect(try await inbox.scan() == Names(damaged: ["a.pdf"], next: 1325))
    #expect(inbox.opened.count == 3)
}

/// One failed attempt proves nothing, however long ago the last scan was.
@Test func aFileIsNotDamagedAfterTheFirstAttempt() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.setOpens(false, "a.pdf")
    _ = try await inbox.scan()
    inbox.wait(600)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf"], next: 720))
}

@Test func aFileThatOpensLaterOrChangesIsNotDamaged() async throws {
    let inbox = Inbox()
    for name in ["a.pdf", "b.pdf"] {
        inbox.files.addFile(inbox[name])
        inbox.setOpens(false, name)
    }
    _ = try await inbox.scan()
    inbox.wait(5)
    _ = try await inbox.scan()
    inbox.wait(120)
    #expect(try await inbox.scan().damaged == ["a.pdf", "b.pdf"])
    inbox.setOpens(true, "a.pdf")
    inbox.wait(600)
    inbox.files.grow(inbox["b.pdf"], modified: inbox.now)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"], unsettled: ["b.pdf"], next: 730))
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf"], unsettled: ["b.pdf"], next: 850))
}

// MARK: Other items

@Test func otherItemsAreIgnoredOrUnsupported() async throws {
    let inbox = Inbox()
    inbox.files.addFolder(inbox["Folder.pdf"])
    inbox.files.addFile(inbox["Folder.pdf/inside.pdf"])
    inbox.files.addFile(inbox[".hidden.pdf"])
    inbox.files.addFile(inbox["hidden.pdf"], isHidden: true)
    inbox.files.addFile(inbox[".a.pdf.icloud"])
    inbox.files.addFile(inbox["b.pdf.icloud"])
    #expect(try await inbox.scan() == Names())
    // Nobody needs the content of an unsupported file.
    inbox.files.addFile(inbox["letter.docx"], isLocal: false)
    #expect(try await inbox.scan() == Names(unsupported: ["letter.docx"]))
    #expect(inbox.files.requestedDownloads.isEmpty)
}

@Test func theNextCheckIsTheEarliestOfAll() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["broken.pdf"])
    inbox.setOpens(false, "broken.pdf")
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.scan().next == 125)
    inbox.files.addFile(inbox["cloud.pdf"], isLocal: false)
    #expect(try await inbox.scan().next == 15)
    inbox.files.addFile(inbox["new.pdf"])
    #expect(try await inbox.scan().next == 10)
    #expect(try await Inbox().scan().next == nil)
}

@Test func aConflictIsPassedOn() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    inbox.files.setConflict(true, inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.wait(5)
    #expect(try await inbox.result().ready.map(\.hasConflict) == [true])
}

// MARK: Errors

@Test func anUnreadableItemDoesNotBlockTheOthers() async throws {
    let inbox = Inbox()
    for name in ["a.pdf", "b.pdf", "c.pdf"] { inbox.files.addFile(inbox[name]) }
    inbox.files.fail(.entry, at: inbox["b.pdf"], with: .accessLost)
    #expect(try await inbox.scan() == Names(unsettled: ["a.pdf", "c.pdf"], unreadable: ["b.pdf"], next: 5))
    inbox.wait(5)
    #expect(try await inbox.scan() == Names(ready: ["a.pdf", "c.pdf"], unreadable: ["b.pdf"], next: 65))
    inbox.files.stopFailing()
    #expect(try await inbox.scan().unsettled == ["b.pdf"])
}

/// A failed look says nothing about the files, so what is known about them stays.
@Test func anInboxThatCannotBeListedIsAnError() async throws {
    let inbox = Inbox()
    inbox.files.addFile(inbox["a.pdf"])
    _ = try await inbox.scan()
    inbox.files.fail(.names, with: .accessLost, times: 1)
    await #expect(throws: FileStoreError.accessLost) { try await inbox.scan() }
    inbox.wait(5)
    #expect(try await inbox.scan().ready == ["a.pdf"])
}

@Test func neverChangesTheInbox() async throws {
    let inbox = Inbox()
    for name in ["a.pdf", "b.pdf", "c.docx"] { inbox.files.addFile(inbox[name], name) }
    inbox.files.addFile(inbox["d.pdf"], isLocal: false)
    inbox.setOpens(false, "b.pdf")
    let before = inbox.files.contents
    for _ in 0..<5 {
        _ = try await inbox.scan()
        inbox.wait(100)
    }
    #expect(inbox.files.contents == before)
    #expect(Set(inbox.files.calls.map(\.call)) == [.names, .entry, .requestDownload])
}

// MARK: The fake itself

@Test func theFakeFollowsTheRulesOfTheRealStore() async throws {
    let a = URL(filePath: "/library/A"), b = URL(filePath: "/library/B"), files = FakeFileStore(folders: a, b)
    let source = a.appending(path: "a.pdf"), target = b.appending(path: "b.pdf")
    files.addFile(source, "first")
    let id = try #require(try files.entry(at: source)).fileID, checksum = try await files.sha256(of: source)

    try await files.moveExclusively(from: source, to: target)
    #expect(try files.entry(at: source) == nil)
    #expect(try files.entry(at: target)?.fileID == id)
    #expect(try await files.sha256(of: target) == checksum)

    files.addFile(source, "second")
    await #expect(throws: FileStoreError.nameTaken) { try await files.moveExclusively(from: source, to: target) }
    await #expect(throws: FileStoreError.notFound) {
        try await files.moveExclusively(from: source, to: URL(filePath: "/library/C/c.pdf"))
    }
    #expect(files.contents.values.map { String(decoding: $0, as: UTF8.self) }.sorted() == ["first", "second"])

    try await files.moveExclusively(from: b, to: a.appending(path: "B"))
    #expect(try files.list(a.appending(path: "B")).map(\.fileID) == [id])
    #expect(try files.names(in: URL(filePath: "/library")) == ["A"])

    files.setLocal(false, source)
    await #expect(throws: FileStoreError.notLocal) { try await files.sha256(of: source) }
    files.setLocal(false, a)
    #expect(throws: FileStoreError.notLocal) { try files.entry(at: source) }
    #expect(throws: FileStoreError.notLocal) { try files.list(a) }
}

@Test func theFakeFailsAtAnyChosenCall() throws {
    let folder = URL(filePath: "/library"), files = FakeFileStore(folders: folder)
    files.failCall(number: 2, with: .noSpace)
    #expect(try files.names(in: folder).isEmpty)
    #expect(throws: FileStoreError.noSpace) { try files.entry(at: folder) }
    #expect(try files.entry(at: folder)?.isDirectory == true)
    #expect(files.calls.map(\.call) == [.names, .entry, .entry])

    // An item that cannot be read lets `list` fail, but not `names`.
    files.addFile(folder.appending(path: "a.pdf"))
    files.fail(.entry, at: folder.appending(path: "a.pdf"), with: .accessLost)
    #expect(throws: FileStoreError.accessLost) { try files.list(folder) }
    #expect(try files.names(in: folder) == ["a.pdf"])
}
