import Foundation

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
