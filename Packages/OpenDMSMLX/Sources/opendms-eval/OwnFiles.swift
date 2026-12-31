import Foundation

/// The only code of this tool that writes: a new file with details, and a temporary folder.
/// It is never given the path of a document that the tool was asked to read.
final class DetailsFile {
    private let handle: FileHandle

    /// Fails if there is something at `url` already.
    init(new url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: url)
    }

    /// Writes at once, so that a long run that is stopped leaves what it found out.
    func append(_ line: String) throws { try handle.write(contentsOf: Data("\(line)\n".utf8)) }
}

/// Holds rendered invented documents while they are measured.
struct TemporaryFolder {
    private let url = URL.temporaryDirectory.appending(path: "opendms-eval-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }

    func add(_ content: Data, name: String) throws -> URL {
        let file = url.appending(path: name)
        try content.write(to: file, options: .withoutOverwriting)
        return file
    }

    func delete() { try? FileManager.default.removeItem(at: url) }
}
