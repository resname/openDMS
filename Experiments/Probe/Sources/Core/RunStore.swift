import Foundation

/// Keeps every run as a file in the app's own container. Nothing is ever deleted.
struct RunStore: Sendable {
    let directory: URL

    /// In the sandbox, Application Support is inside the app's container.
    static func standard() -> RunStore {
        RunStore(directory: URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "Probe"))
    }

    var lastNumber: Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            name.wholeMatch(of: /run-(\d+)\.json/).flatMap { Int($0.1) }
        }.max() ?? 0
    }

    /// The most recent run, or `nil` if there is none yet.
    func loadLast() throws -> ProbeRun? {
        let number = lastNumber
        guard number > 0 else { return nil }
        return try JSONDecoder().decode(ProbeRun.self, from: Data(contentsOf: file(number)))
    }

    func save(_ run: ProbeRun) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(run).write(to: file(run.number), options: .atomic)
    }

    func saveLog(_ text: String, run: Int, at time: Date) throws -> URL {
        let folder = directory.appending(path: "Logs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = LocalTime.text(time).replacing(":", with: "").replacing(" ", with: "-")
        let url = folder.appending(path: "probe-log-run-\(run)-\(stamp).txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func file(_ number: Int) -> URL { directory.appending(path: "run-\(number).json") }
}
