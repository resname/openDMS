import Foundation
import OpenDMSCore
import OpenDMSPlatform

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

// MARK: Test folder

/// The only place where the tool works. The database, the inbox of every second seed and some
/// foreign files are outside the library.
struct TestFolder {
    /// Items in the library that belong to nobody. Folder renames collide with them.
    static let foreignNames = ["Archive", "Empty", "Link", "Notes.txt"], foreignNamesInside = ["Drafts"]
    static let folderNames = [
        "Agreements", "Bistró", "Café", "Car", "Contracts", "Insurance",
        "Levies", "Office", "Policies", "Taxes", "Vehicle", "Work",
    ]
    static let years = ["2025", "2026"]
    private static let marker = ".opendms-crashtest"

    let root: URL
    let libraryName = "Library"
    /// Relative to the test folder.
    let inboxName: String

    var library: URL { root.appending(path: libraryName, directoryHint: .isDirectory) }
    var inbox: URL { root.appending(path: inboxName, directoryHint: .isDirectory) }
    var database: URL { root.appending(path: "Database/openDMS.sqlite") }
    var list: URL { root.appending(path: "originals.json") }
    /// Files that the tool writes itself.
    let ownFiles: Set = [
        "originals.json", "Database/openDMS.sqlite", "Database/openDMS.sqlite-wal", "Database/openDMS.sqlite-shm",
    ]
    var ownFolders: Set<String> { [libraryName, inboxName, "Database"] }

    /// Opens a folder that `init(documents:seed:)` has created, and refuses everything else.
    init(library path: String) throws {
        let library = URL(filePath: path, directoryHint: .isDirectory)
        root = library.deletingLastPathComponent()
        let marker = try? DiskItem(at: library.appending(path: Self.marker).path(percentEncoded: false)).content
        guard marker == .file(sha256: DiskItem.sha256(Data(Self.markerText(library).utf8))) else {
            throw UsageError(message: "\(path) was not created by this tool. The worker moves files at random.")
        }
        let inside = library.appending(path: "_Inbox").path(percentEncoded: false)
        inboxName = FileManager.default.fileExists(atPath: inside) ? "Library/_Inbox" : "Inbox"
        guard FileManager.default.fileExists(atPath: database.path(percentEncoded: false))
        else { throw UsageError(message: "\(path) has no database.") }
    }

    /// Creates everything in a new temporary folder and writes the list of all originals.
    init(documents: Int, seed: UInt64) throws {
        root = URL.temporaryDirectory
            .appending(path: "opendms-crashtest-\(seed)-\(UUID().uuidString)", directoryHint: .isDirectory)
        inboxName = seed.isMultiple(of: 2) ? "Inbox" : "Library/_Inbox"
        var random = SeededGenerator(seed: seed), originals: [Original] = []
        func add(_ path: String, _ place: Original.Place? = nil) throws -> DiskItem {
            let item = try DiskItem(at: url(path).path(percentEncoded: false))
            originals.append(Original(
                place: place ?? .fixed(path: path), content: item.content, fileID: item.fileID, modified: item.modified))
            return item
        }
        func url(_ path: String) -> URL { root.appending(path: path) }
        func createFolder(_ path: String) throws {
            try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true)
        }
        /// Every content is different, but many have the same size.
        func write(_ path: String) throws {
            let size = [2_000, 2_000, 30_000, 400_000].randomElement(using: &random)!
            var data = Data("%PDF-1.4 \(path) \(seed)\n".utf8)
            while data.count < size { withUnsafeBytes(of: random.next()) { data.append(contentsOf: $0) } }
            try data.write(to: url(path), options: .withoutOverwriting)
        }

        for folder in ownFolders { try createFolder(folder) }
        for folder in ["Outside", "Library/Archive", "Library/Empty", "Library/.cache"] {
            try createFolder(folder)
            _ = try add(folder)
        }
        let marker = "Library/\(Self.marker)"
        try Data(Self.markerText(library).utf8).write(to: url(marker), options: .withoutOverwriting)
        _ = try add(marker)
        try FileManager.default.createSymbolicLink(
            atPath: url("Library/Link").path(percentEncoded: false), withDestinationPath: "../Outside")
        _ = try add("Library/Link")
        for file in [
            "Outside/Neighbour.pdf", "Outside/.hidden", "Library/Notes.txt", "Library/.hidden.pdf", "Library/Archive/Old.pdf",
            "Library/.cache/Keep.pdf", "\(inboxName)/.DS_Store",
        ] {
            try write(file)
            _ = try add(file)
        }

        // IDs from the seed, so that the store returns everything in the same order in every run.
        func id() -> UUID {
            withUnsafeBytes(of: (random.next(), random.next())) { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }
        let foreignFiles = [
            "Work": ["Drafts/Draft.pdf"], "Car": [".hidden.pdf"], "Taxes": ["Already here.pdf", "2025/Already here.pdf"],
        ]
        let store = try SQLiteStore(url: database)
        for path in ["Work", "Work/Contracts", "Car", "Café", "Taxes", "Insurance"] {
            let folder = Folder(
                id: FolderID(rawValue: id()), path: path, fileID: nil, details: "", subfolderPerYear: path == "Taxes",
                isActive: true)
            try createFolder("Library/\(path)")
            try store.save(folder)
            for foreign in foreignFiles[path] ?? [] {
                if let slash = foreign.firstIndex(of: "/") {
                    let subfolder = String(foreign[..<slash])
                    try createFolder("Library/\(path)/\(subfolder)")
                    _ = try add("Library/\(path)/\(subfolder)", .folder(id: folder.id.rawValue.uuidString, path: subfolder))
                }
                try write("Library/\(path)/\(foreign)")
                _ = try add("Library/\(path)/\(foreign)", .folder(id: folder.id.rawValue.uuidString, path: foreign))
            }
        }
        for number in 1...documents {
            let name = "Scan \(number).pdf", document = DocumentID(rawValue: id())
            try write("\(inboxName)/\(name)")
            let item = try add("\(inboxName)/\(name)", .document(id: document.rawValue.uuidString, inboxName: name))
            guard case .file(let sha256) = item.content else { continue }
            // One half is filed automatically, the other one after the user confirmed.
            let isCertain = number.isMultiple(of: 2)
            try store.save(Document(
                id: document, state: isCertain ? .pending : .review, location: .inbox(name: name), originalName: name,
                fileID: item.fileID, size: item.size, sha256: sha256, reasons: isCertain ? [] : [.needsConfirmation],
                metadata: nil, folderID: nil, receivedAt: Date(), filedAt: nil))
        }
        try JSONEncoder().encode(originals).write(to: list, options: .withoutOverwriting)
    }

    /// Names the place, so that a copy of the marker somewhere else is worth nothing.
    private static func markerText(_ library: URL) -> String {
        "Created by opendms-crashtest at \(library.path(percentEncoded: false))\n"
    }
}

// MARK: Parent

/// Starts one worker after the other, kills them and checks the files each time.
struct Parent {
    private struct Failure: Error { let reason: String }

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
    private var openEntriesAtRecovery = 0
    private var findings = Verifier.Findings()
    private var lastMessages: [String] = []
    private let start = ContinuousClock.now

    init(operations: Int, seed: UInt64) throws {
        self.operations = operations
        self.seed = seed
        folder = try TestFolder(documents: 200, seed: seed)
        verifier = try Verifier(folder: folder)
        // Not the same numbers as for the files.
        random = SeededGenerator(seed: ~seed)
    }

    /// - Returns: The exit status: 0 if everything is proven, 1 after a failure, 2 if the run
    ///   did not interrupt enough to prove anything.
    mutating func run() throws -> Int32 {
        // A worker that is gone must not end the parent as well.
        signal(SIGPIPE, SIG_IGN)
        do {
            try check(.afterRecovery)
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
        if isDuringRecovery, verifier.hasUnfinishedEntries { return .duringRecovery(delay: delay) }
        return .afterStart(skip: skip, delay: delay)
    }

    private mutating func check(_ moment: Verifier.Moment) throws {
        checks += 1
        findings = try verifier.verify(moment)
        guard findings.isClean else {
            let reasons = findings.problems.isEmpty ? ["\(findings.unresolved) entries still planned"] : findings.problems
            let more = reasons.count > 10 ? "\n  and \(reasons.count - 10) more" : ""
            throw Failure(reason: "\(moment), check \(checks):\n  " + reasons.prefix(10).joined(separator: "\n  ") + more)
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
                    if verifier.hasUnfinishedEntries { openEntriesAtRecovery += 1 }
                    if case .duringRecovery(let time) = kill { deadline = .now + time }
                case .recovered:
                    deadline = nil
                    try check(.afterRecovery)
                    worker.goOn()
                case .started:
                    if let delay, deadline == nil {
                        if startsToSkip == 0 { deadline = .now + delay }
                        startsToSkip -= 1
                    }
                case .stopped: break loop
                case .roundUndone:
                    try check(.afterRecovery)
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
        while case .message(let message) = try worker.next(until: nil) { try follow(message, &phase) }
        guard worker.waitForEnd() == .killed else { throw Failure(reason: "a worker ended before it could be killed") }
        kills += 1
        note("-- killed, \(phase.work ?? "between operations") \(phase.passed)")
        if case .atFaultPoint = kill { faultKills[phase, default: 0] += 1 } else { timedKills[phase, default: 0] += 1 }
        try check(.afterKill)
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
            for outcome in message.text.split(separator: " ") { recoveryOutcomes[String(outcome), default: 0] += 1 }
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
        print("recovery: \(openEntriesAtRecovery) runs with open entries; "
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

/// This tool once more, as a worker, and the two pipes to it.
final class WorkerProcess {
    enum Event { case message(Message), timeIsUp, ended }
    enum End: Equatable { case exited(Int32), killed, crashed(signal: Int32) }

    private let process = Process(), input = Pipe(), output = Pipe()
    private let events = kqueue()
    private var received: [UInt8] = []

    init(_ arguments: [String]) throws {
        var isReadable = kevent(
            ident: UInt(output.fileHandleForReading.fileDescriptor), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0,
            data: 0, udata: nil)
        guard kevent(events, &isReadable, 1, nil, 0, nil) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        process.executableURL = Bundle.main.executableURL
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }

    deinit { close(events) }

    /// - Parameter deadline: Counts even if there are messages left. Without one, a minute.
    func next(until deadline: ContinuousClock.Instant?) throws -> Event {
        let end = deadline ?? .now + .seconds(60)
        while true {
            let left = end - .now
            if left <= .zero { return .timeIsUp }
            if let newline = received.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: received[..<newline], as: UTF8.self)
                received.removeSubrange(...newline)
                guard let message = Message(line: line) else { throw UsageError(message: "A worker said: \(line)") }
                return .message(message)
            }
            // `poll` knows only whole milliseconds.
            var time = timespec(left), event = Darwin.kevent()
            guard kevent(events, nil, 0, &event, 1, &time) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 1 << 14)
            let count = read(output.fileHandleForReading.fileDescriptor, &chunk, chunk.count)
            if count == 0 { return .ended }
            if count > 0 { received += chunk[..<count] }
        }
    }

    func goOn(isLast: Bool = false) {
        let input = input.fileHandleForWriting
        if isLast { try? input.close() } else { try? input.write(contentsOf: Data("go\n".utf8)) }
    }

    func kill() { Darwin.kill(process.processIdentifier, SIGKILL) }

    func waitForEnd() -> End {
        process.waitUntilExit()
        if process.terminationReason == .exit { return .exited(process.terminationStatus) }
        return process.terminationStatus == SIGKILL ? .killed : .crashed(signal: process.terminationStatus)
    }

    /// Leaves no worker behind, whatever happened.
    func end() {
        if process.isRunning { kill() }
        process.waitUntilExit()
    }
}
