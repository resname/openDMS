import Foundation

/// The numbers of a run. All durations count only time in which the Mac was awake
/// and the app was open, so for a file that arrived during sleep or while the app
/// was closed the clock starts at wake or launch.
struct FileTimes: Equatable, Sendable {
    /// From arrival, wake or launch until a scan discovered the file.
    var untilSeen: TimeInterval
    /// The app was opened or the Mac woke up after the file arrived.
    var waitedForLaunchOrWake: Bool
    /// While the file was known but its content was not on this Mac. `nil` while that lasts.
    var download: TimeInterval?
    /// The rest of the time until the file counted as ready.
    var localCheck: TimeInterval?

    /// The pass criterion of E1.
    var isWithinTwoMinutes: Bool {
        guard let download, let localCheck else { return false }
        return untilSeen + download + localCheck <= 120
    }

    /// Explains a missed criterion: true if only the download took too long.
    var isWithinTwoMinutesWithoutDownload: Bool {
        guard let localCheck else { return false }
        return untilSeen + localCheck <= 120
    }
}

extension ProbeRun {
    func activeTime(from start: Date, to end: Date) -> TimeInterval {
        activePeriods.reduce(0) { sum, period in
            sum + max(0, min(end, period.end ?? end).timeIntervalSince(max(start, period.start)))
        }
    }

    func times(of file: TrackedFile) -> FileTimes {
        let period = activePeriods.last { $0.start <= file.firstSeen && file.firstSeen <= $0.end ?? file.firstSeen }
        let download = file.downloads.contains { $0.end == nil }
            ? nil : file.downloads.reduce(0) { $0 + activeTime(from: $1.start, to: $1.end!) }
        return FileTimes(
            untilSeen: activeTime(from: file.arrivedAfter, to: file.firstSeen),
            waitedForLaunchOrWake: period.map { $0.start > file.arrivedAfter } ?? false,
            download: download,
            localCheck: file.firstReady.flatMap { ready in
                download.map { activeTime(from: file.firstSeen, to: ready) - $0 }
            }
        )
    }

    /// One line without personal data. Waiting files and checks are counted
    /// separately, so a log that is saved too early does not look like a pass.
    func summary(version: String) -> String {
        let times = files.map(times(of:))
        let readyTimes = files.filter { $0.firstReady != nil }.map { activeTime(from: $0.firstSeen, to: $0.firstReady!) }
        let unfinished = files.filter { !$0.isGone && $0.checksum == nil }
        let seenBy = Trigger.allCases.map { trigger in
            "\(trigger.rawValue) \(files.count { $0.firstSeenBy == trigger })"
        }.joined(separator: ", ")

        return [
            "SUMMARY",
            "probe version \(version)",
            "run \(number)",
            "files seen \(files.count)",
            "files ready \(files.count { $0.checksum != nil })",
            "ready within 2 min including download \(times.count { $0.isWithinTwoMinutes })",
            "ready within 2 min without download \(times.count { $0.isWithinTwoMinutesWithoutDownload })",
            "incomplete reads \(incompleteReads)",
            "longest arrival to first seen \(longest(times.filter { !$0.waitedForLaunchOrWake }.map(\.untilSeen)))",
            "longest launch or wake to first seen \(longest(times.filter(\.waitedForLaunchOrWake).map(\.untilSeen)))",
            "longest first seen to ready \(longest(readyTimes))",
            "longest iCloud download \(longest(times.compactMap(\.download).filter { $0 > 0 }))",
            "longest local check \(longest(times.compactMap(\.localCheck)))",
            "first seen by \(seenBy)",
            "rehash ok \(rehashesOK)",
            "rehash still due \(files.reduce(0) { $0 + $1.rehashesDue.count })",
            "rehash not possible \(rehashesImpossible)",
            "arrived but not seen yet \(waitingArrivals.count)",
            "waiting for download \(unfinished.count { $0.isPlaceholder })",
            "on the Mac but not ready \(unfinished.count { !$0.isPlaceholder })",
            "disappeared before ready \(files.count { $0.isGone && $0.checksum == nil })",
            "replaced after ready \(replacedAfterReady)",
            "already there at start \(alreadyThere?.count ?? 0)",
            "other items ignored \(otherItems)",
            "problems \(problems)",
        ].joined(separator: " | ")
    }

    /// The whole log as text. The last line is the summary.
    func report(version: String) -> String {
        let times = files.map { file in
            let times = times(of: file)
            return [
                "#\(file.number)", seconds(times.untilSeen),
                times.waitedForLaunchOrWake ? "launch or wake" : "arrival",
                times.download.map(seconds) ?? "not finished", times.localCheck.map(seconds) ?? "not finished",
            ].joined(separator: "\t")
        }
        return (
            ["time\tfile\ttype\tbytes\tevent\ttrigger"] + lines.map(\.text)
                + ["", "Times per file. Only time with the Mac awake and the app open counts.",
                   "file\tuntil seen\tcounted from\tiCloud download\tlocal check"] + times
                + ["", summary(version: version), ""]
        ).joined(separator: "\n")
    }

    private func longest(_ values: [TimeInterval]) -> String {
        values.max().map(seconds) ?? "none"
    }

    /// Rounded up, so a number is never better than what was measured.
    private func seconds(_ value: TimeInterval) -> String {
        "\(Int(value.rounded(.up))) s"
    }
}

extension LogLine {
    var text: String {
        [
            LocalTime.text(time),
            file.map { "#\($0)" } ?? "-", kind?.rawValue ?? "-", size.map(String.init) ?? "-",
            event, trigger?.rawValue ?? "-",
        ].joined(separator: "\t")
    }
}

enum LocalTime {
    static func text(_ time: Date) -> String {
        time.formatted(.verbatim(
            """
            \(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \
            \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)
            """,
            timeZone: .current, calendar: Calendar(identifier: .gregorian)
        ))
    }
}
