import Foundation
import OpenDMSCore

/// Experiment E4: files, corrects, undoes and renames at random while the process is killed.
/// Works only in a temporary folder of its own.
@main
struct Main {
    static let usage = """
        usage: opendms-crashtest run --operations <n> --seed <n>
               opendms-crashtest worker --library <path> --seed <n>

        run       creates 200 files in a new temporary folder, lets a worker move them, kills it
                  again and again and checks all files after every kill
        worker    used by run; accepts only a library that run has created
        """

    static func main() async {
        do {
            var arguments = CommandLine.arguments.dropFirst()
            switch arguments.popFirst() {
            case "run":
                let options = try Options(arguments, known: ["--operations", "--seed"])
                let operations: Int = try options.number("--operations")
                guard operations > 0 else { throw UsageError(message: "--operations must be 1 or more.") }
                var parent = try Parent(operations: operations, seed: options.number("--seed"))
                exit(try parent.run())
            case "worker":
                let options = try Options(
                    arguments, known: ["--library", "--seed", "--limit", "--stop-at", "--stop-in", "--skip", "--undo-all"])
                let point = try options["--stop-at"].map { name in
                    guard let point = FaultPoint.allCases.first(where: { "\($0)" == name })
                    else { throw UsageError(message: "Unknown fault point: \(name)") }
                    return point
                }
                let kind = try options["--stop-in"].map { name in
                    guard let kind = OperationKind(rawValue: name)
                    else { throw UsageError(message: "Unknown operation: \(name)") }
                    return kind
                }
                var worker = try Worker(
                    folder: TestFolder(library: options.text("--library")), seed: options.number("--seed"),
                    limit: options.number("--limit", default: .max),
                    stop: point.map { ($0, kind, try options.number("--skip", default: 0)) },
                    undoesAll: options.number("--undo-all", default: 0) == 1)
                await worker.run()
            case "--help", "-h", "help": print(usage)
            default: throw UsageError(message: "Which command?")
            }
        } catch let error as UsageError {
            fail("\(error.message)\n\n\(usage)", status: 64)
        } catch {
            fail("\(error)", status: 1)
        }
    }

    private static func fail(_ message: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(status)
    }
}

struct UsageError: Error {
    let message: String
}

/// Pairs of `--name value`.
struct Options {
    private var values: [String: String] = [:]

    init(_ arguments: ArraySlice<String>, known: Set<String>) throws {
        var rest = arguments
        while let name = rest.popFirst() {
            guard known.contains(name) else { throw UsageError(message: "Unknown option: \(name)") }
            guard let value = rest.popFirst(), !value.hasPrefix("--") else { throw UsageError(message: "\(name) needs a value.") }
            values[name] = value
        }
    }

    subscript(name: String) -> String? { values[name] }

    func text(_ name: String) throws -> String {
        guard let text = values[name] else { throw UsageError(message: "\(name) is missing.") }
        return text
    }

    func number<Value: FixedWidthInteger>(_ name: String, default standard: Value? = nil) throws -> Value {
        if let standard, values[name] == nil { return standard }
        guard let number = Value(try text(name)) else { throw UsageError(message: "\(name) needs a number.") }
        return number
    }
}

/// Starts one worker after the other, kills them and checks the files each time.
struct Parent {
    private struct Failure: Error { let reason: String }
    private struct SetupFailed: Error, CustomStringConvertible {
        let folder: TestFolder
        let reason: any Error
        var description: String {
            "Could not create the test folder \(folder.root.path(percentEncoded: false)): \(reason)"
        }
    }

    /// How a worker ends. A fault point is reached exactly, the time is as good as the system.
    private enum Kill {
        case atFaultPoint(FaultPoint, in: OperationKind?, skip: Int)
        /// After the start of an operation, the first one or a later one.
        case afterStart(skip: Int, delay: Duration)
        /// After the start of recovery, only if it has something to do. If it is over sooner,
        /// after the start of the first operation.
        case duringRecovery(delay: Duration)
        case none
    }

    /// What the worker did when it was killed, as far as it said so.
    private struct Phase: Hashable {
        /// An operation kind or `recovery`. Nothing between two operations.
        var work: String?
        var passed = "start"
    }

    private let operations: Int
    private let seed: UInt64
    private let folder: TestFolder
    private var verifier: Verifier
    private var random: SeededGenerator

    private var started = 0, kills = 0, checks = 0
    private var startedKinds: [String: Int] = [:], recoveryOutcomes: [String: Int] = [:]
    private var faultKills: [Phase: Int] = [:], timedKills: [Phase: Int] = [:]
    private var killsWithOpenEntry = 0
    private var findings = Verifier.Findings()
    private var lastMessages: [String] = []
    private let start = ContinuousClock.now

    init(operations: Int, seed: UInt64) throws {
        self.operations = operations
        self.seed = seed
        folder = TestFolder(seed: seed)
        do {
            try folder.create(documents: 200, seed: seed)
            verifier = try Verifier(folder: folder)
        } catch {
            throw SetupFailed(folder: folder, reason: error)
        }
        // Not the same numbers as for the files.
        random = SeededGenerator(seed: ~seed)
    }

    /// - Returns: The exit status: 0 if everything is proven, 1 after a failure, 2 if the run
    ///   did not interrupt enough to prove anything.
    mutating func run() throws -> Int32 {
        // A worker that is gone must not end the parent as well.
        signal(SIGPIPE, SIG_IGN)
        do {
            try check(.afterRecovery(outcomes: []))
            while started < operations { try runWorker(nextKill(), limit: operations - started) }
            try runWorker(.none, limit: 0, undoesAll: true)
            try check(.afterUndoingAll)
        } catch {
            printResult(failed: true)
            print("FAILED: \((error as? Failure)?.reason ?? "\(error)")")
            print("seed \(seed), files kept in \(folder.root.path(percentEncoded: false))")
            print("last messages of the workers:")
            for message in lastMessages.suffix(30) { print("  \(message)") }
            return 1
        }
        printResult()
        // The last check has found nothing in it that the tool did not create.
        try FileManager.default.removeItem(at: folder.root)
        let gaps = self.gaps
        guard gaps.isEmpty else {
            print("NOT PROVEN: never interrupted \(gaps.joined(separator: ", "))")
            return 2
        }
        return 0
    }

    /// Always takes the same number of random numbers, so that the next decision does not
    /// depend on which one this was.
    private mutating func nextKill() -> Kill {
        let point = FaultPoint.allCases.randomElement(using: &random)!, skip = Int.random(in: 0..<3, using: &random)
        let delay = Duration.microseconds(Int.random(in: 0...40_000, using: &random))
        let isTimed = Bool.random(using: &random), isDuringRecovery = Int.random(in: 0..<3, using: &random) == 0
        if !isTimed {
            // Rare combinations get their turn: what the first half did not interrupt is aimed at.
            if started > operations / 2, let gap = missing.first { return .atFaultPoint(gap.point, in: gap.kind, skip: 0) }
            // Taken names are rare, and only a repeated move passes fault points during recovery.
            return .atFaultPoint(point, in: nil, skip: point == .afterRetarget || verifier.expectsRepeatedMove ? 0 : skip)
        }
        if isDuringRecovery, verifier.hasOpenEntries { return .duringRecovery(delay: delay) }
        return .afterStart(skip: skip, delay: delay)
    }

    private mutating func check(_ moment: Verifier.Moment) throws {
        checks += 1
        findings = try verifier.verify(moment)
        guard findings.isClean else {
            let reasons = findings.problems.isEmpty ? ["\(findings.unresolved) entries still planned"] : findings.problems
            let more = reasons.count > 10 ? "\n  and \(reasons.count - 10) more" : ""
            let name = "\(moment)".prefix { $0 != "(" }
            throw Failure(
                reason: "\(name), check \(checks):\n  " + reasons.prefix(10).joined(separator: "\n  ") + more)
        }
    }

    // MARK: One worker

    private mutating func runWorker(_ kill: Kill, limit: Int, undoesAll: Bool = false) throws {
        var arguments = [
            "worker", "--library", folder.library.path(percentEncoded: false), "--seed", "\(random.next())",
            "--limit", "\(limit)", "--undo-all", undoesAll ? "1" : "0",
        ]
        if case .atFaultPoint(let point, let kind, let skip) = kill {
            arguments += ["--stop-at", "\(point)", "--skip", "\(skip)"] + (kind.map { ["--stop-in", $0.rawValue] } ?? [])
        }
        let worker = try WorkerProcess(arguments)
        defer { worker.end() }
        note("-- worker, \(kill)")

        var phase = Phase(), deadline: ContinuousClock.Instant?, delay: Duration?, startsToSkip = 0
        switch kill {
        case .afterStart(let skip, let time): (delay, startsToSkip) = (time, skip)
        case .duringRecovery(let time): delay = time
        case .atFaultPoint, .none: break
        }

        loop: while true {
            switch try worker.next(until: deadline) {
            case .timeIsUp where deadline == nil: throw Failure(reason: "a worker did nothing for a minute")
            case .timeIsUp: break loop
            case .ended: throw Failure(reason: "a worker ended by itself, \(worker.waitForEnd())")
            case .message(let message):
                try follow(message, &phase)
                switch message.name {
                case .recovering:
                    if case .duringRecovery(let time) = kill { deadline = .now + time }
                case .recovered:
                    deadline = nil
                    try check(.afterRecovery(outcomes: message.words))
                    worker.goOn()
                case .started:
                    if let delay, deadline == nil {
                        if startsToSkip == 0 { deadline = .now + delay }
                        startsToSkip -= 1
                    }
                case .stopped: break loop
                case .roundUndone:
                    try check(.afterRecovery(outcomes: []))
                    worker.goOn()
                case .finished:
                    worker.goOn(isLast: true)
                    guard worker.waitForEnd() == .exited(0) else { throw Failure(reason: "a worker did not end properly") }
                    return
                case .passed, .ended, .failed: break
                }
            }
        }

        worker.kill()
        // What it still said before it died counts as well.
        // If recovery was over, the worker did nothing afterwards but wait.
        var moment = Verifier.Moment.afterKill
        while case .message(let message) = try worker.next(until: nil) {
            try follow(message, &phase)
            if message.name == .recovered { moment = .afterRecovery(outcomes: message.words) }
        }
        guard worker.waitForEnd() == .killed else { throw Failure(reason: "a worker ended before it could be killed") }
        kills += 1
        note("-- killed, \(phase.work ?? "between operations") \(phase.passed)")
        if case .atFaultPoint = kill { faultKills[phase, default: 0] += 1 } else { timedKills[phase, default: 0] += 1 }
        try check(moment)
        if verifier.hasOpenEntries { killsWithOpenEntry += 1 }
    }

    private mutating func follow(_ message: Message, _ phase: inout Phase) throws {
        note("\(message.name) \(message.text)")
        switch message.name {
        case .recovering: phase = Phase(work: "recovery")
        case .started:
            started += 1
            let kind = String(message.text.prefix { $0 != " " })
            startedKinds[kind, default: 0] += 1
            phase = Phase(work: kind)
        case .passed, .stopped: phase.passed = message.text
        case .recovered:
            for outcome in message.words { recoveryOutcomes[String(outcome.prefix { $0 != ":" }), default: 0] += 1 }
            phase = Phase()
        case .ended, .roundUndone, .finished: phase = Phase()
        case .failed: throw Failure(reason: "unexpected error in a worker: \(message.text)")
        }
    }

    private mutating func note(_ text: String) {
        lastMessages.append(text)
        if lastMessages.count > 200 { lastMessages.removeFirst(100) }
    }

    // MARK: Result

    private static let points = FaultPoint.allCases.map { "\($0)" }

    /// Every fault point in every kind of operation has to be interrupted at least once.
    private var missing: [(kind: OperationKind, point: FaultPoint)] {
        OperationKind.allCases.flatMap { kind in FaultPoint.allCases.map { (kind: kind, point: $0) } }.filter { kind, point in
            // A folder never gets a suffix.
            if point == .afterRetarget, kind == .folderRename || kind == .folderUndo { return false }
            return faultKills[Phase(work: kind.rawValue, passed: "\(point)")] == nil
        }
    }

    private var gaps: [String] {
        let recoveryWasKilled = (Array(faultKills.keys) + timedKills.keys).contains { $0.work == "recovery" }
        return missing.map { "\($0.kind) \($0.point)" } + (recoveryWasKilled ? [] : ["recovery"])
            + (kills * 5 > operations ? [] : ["often enough, only \(kills) times"])
    }

    private func printResult(failed: Bool = false) {
        print("\(started) operations, \(kills) kills, \(findings.lost) lost, \(findings.duplicated) duplicated, "
            + "\(findings.unresolved) unresolved" + (failed ? ", FAILED" : ""))
        print("\(checks) checks, \((ContinuousClock.now - start).components.seconds) seconds")
        print("started: " + list(startedKinds, OperationKind.allCases.map(\.rawValue)))
        print("\(killsWithOpenEntry) kills left an open entry; recovery: "
            + list(recoveryOutcomes, recoveryOutcomes.keys.sorted()))
        for (title, kills) in [("at a fault point", faultKills), ("after a random time", timedKills)] {
            print("killed \(title): \(kills.values.reduce(0, +))")
            for work in OperationKind.allCases.map(\.rawValue) + ["recovery"] {
                print("  \(work): " + list(
                    Dictionary(uniqueKeysWithValues: kills.filter { $0.key.work == work }.map { ($0.key.passed, $0.value) }),
                    ["start"] + Self.points))
            }
            print("  between operations: \(kills.filter { $0.key.work == nil }.values.reduce(0, +))")
        }
    }

    private func list(_ counts: [String: Int], _ names: [String]) -> String {
        names.map { "\($0) \(counts[$0] ?? 0)" }.joined(separator: ", ")
    }
}
