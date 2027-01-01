import Foundation
import Testing

/// Guards the main safety rule: no code deletes, overwrites or edits a user's document,
/// and a single call moves one.
///
/// This catches mistakes, not intent: it knows the usual names, and there are other ways
/// to change a file. The scan covers plain text, so it also finds the names in comments
/// and strings. Rewording a comment is easier than telling code and text apart.
@Test func onlyOneCallCanMoveADocument() throws {
    let repository = URL(filePath: #filePath)
        .deletingLastPathComponent()  // OpenDMSPlatformTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // OpenDMS
        .deletingLastPathComponent()  // Packages
        .deletingLastPathComponent()
    for source in try SourceFile.all(in: repository) {
        let found = forbiddenCalls(in: source.text, path: source.path)
        #expect(found.isEmpty, "\(source.path) contains \(found.joined(separator: ", "))")
    }
}

/// These handle only files of openDMS itself: models, the database, and in the evaluation
/// tool a new file with results and a temporary folder with invented documents.
private let filesOfTheApp: Set = [
    "Packages/OpenDMS/Sources/OpenDMSPlatform/ModelDownloader.swift",
    "Packages/OpenDMS/Sources/OpenDMSPlatform/SQLiteStore/SQLiteStore+Repair.swift",
    "Packages/OpenDMSMLX/Sources/opendms-eval/OwnFiles.swift",
]
private let fileThatMoves = "Packages/OpenDMS/Sources/OpenDMSPlatform/CoordinatedFileStore.swift"

private func forbiddenCalls(in text: String, path: String) -> [String] {
    if filesOfTheApp.contains(path) { return [] }
    let calls = #/
        removeItem | trashItem | replaceItem | moveItem | copyItem
        | \b unlink (?:at)? `? \s* \(  |  \b rename `? \s* \(  |  \. \s* rename \b  |  renameat  |  renamex_np
        | \. \s* write \s* \( \s* to  |  createFile \s* \(  |  FileHandle \s* \( \s* for(?:Writing|Updating)
        | truncate `? \s* \(  |  copyfile  |  clonefile
        | \b OutputStream \b  |  \b f(?:re)?open \s* \(  |  \b O_(?:WRONLY|RDWR|TRUNC|CREAT) \b  |  \b rmdir \s* \(
        | \b recycle \s* \(  |  setUbiquitous
        # Collections have a method of the same name, so a value before the dot is allowed. The
        # dot has to be on the same line, because a comment can end in one.
        | \b (?:Darwin|Foundation) \s* \. \s* remove \b
        | (?<allowed> \. \h* | \b func \s+ )? \b remove `? \s* \(
        # Setting the name in URLResourceValues renames a file.
        | setResourceValue
        /#
    // By default, "Darwin.unlink" counts as one word without a boundary inside.
    var found = text.matches(of: calls.wordBoundaryKind(.simple))
        .filter { $0.output.allowed == nil }.map { String($0.output.0) }
    // Exactly one: a second call would be a second way of moving.
    if path == fileThatMoves, let index = found.firstIndex(of: "renamex_np") { found.remove(at: index) }
    return found
}

private struct SourceFile {
    struct Missing: Error, Equatable { let folder: String }

    /// Relative to the repository.
    let path: String
    let text: String

    /// All Swift files that can reach a document. The app does not exist from the start,
    /// but a wrong path to one of the packages must not go unnoticed.
    static func all(in repository: URL) throws -> [SourceFile] {
        let required = [
            "Packages/OpenDMS/Sources/OpenDMSCore", "Packages/OpenDMS/Sources/OpenDMSPlatform", "Packages/OpenDMSMLX/Sources",
        ]
        return try required.flatMap { folder in
            let files = try swiftFiles(in: folder, of: repository)
            if files.isEmpty { throw Missing(folder: folder) }
            return files
        } + swiftFiles(in: "App", of: repository)
    }

    private static func swiftFiles(in folder: String, of repository: URL) throws -> [SourceFile] {
        let directory = repository.appending(path: folder)
        let paths = FileManager.default.enumerator(atPath: directory.path(percentEncoded: false))?.compactMap { $0 as? String } ?? []
        return try paths.filter { $0.hasSuffix(".swift") }.map {
            SourceFile(path: "\(folder)/\($0)", text: try String(contentsOf: directory.appending(path: $0), encoding: .utf8))
        }
    }
}

@Test(arguments: [
    "try FileManager.default.removeItem(at: url)", "try manager.trashItem(at: url, resultingItemURL: nil)",
    "_ = try manager.replaceItemAt(a, withItemAt: b)", "try manager.moveItem(at: a, to: b)",
    "try manager.copyItem(at: a, to: b)", "unlink(path)", "Darwin.unlink(path)", "unlinkat(folder, name, 0)",
    "rename(a, b)", "Darwin.rename(a, b)", "rename (a, b)", "`rename`(a, b)", "let move = Darwin.rename",
    "renameat(x, a, y, b)", "renameatx_np(x, a, y, b, 4)", "renamex_np(a, b, 4)",
    "try data.write(to: url)", "try text.write(\n    to: url, atomically: true)", "data.write(toFile: path)",
    "manager.createFile(atPath: path, contents: nil)", "try FileHandle(forWritingTo: url)",
    "FileHandle(forWritingAtPath: path)", "try FileHandle(forUpdating: url)", "truncate(path, 0)", "ftruncate(file, 0)",
    "try handle.truncate(atOffset: 0)", "copyfile(a, b, nil, 0)", "fcopyfile(a, b, nil, 0)", "clonefile(a, b, 0)",
    "let url = \"https://example.com\"; rename(a, b)",
    "OutputStream(url: url, append: false)", "fopen(path, \"w\")", "freopen(path, \"w\", file)",
    "open(path, O_WRONLY)", "open(path, O_RDWR)", "open(path, O_RDONLY | O_TRUNC)", "open(path, O_CREAT, 0o600)",
    "remove(path)", "if remove(path) != 0 {}", "Darwin.remove(path)", "Darwin . remove (path)", "let delete = Darwin.remove",
    "rmdir(path)", "Darwin.rmdir(path)",
    // A dot at the end of the line before does not make it a method.
    "// Now it can go.\n    remove(path)", "/// Deletes the file.\n    remove(path)", "let numbers = 1...\n    remove(path)",
    "NSWorkspace.shared.recycle([url])", "try manager.setUbiquitous(false, itemAt: a, destinationURL: b)",
    "try url.setResourceValues(values)", "try url.setResourceValue(name, forKey: .nameKey)",
])
func findsForbiddenCalls(line: String) {
    #expect(forbiddenCalls(in: "func work() {\n    \(line)\n}", path: "App/AppModel.swift").count == 1)
    for file in filesOfTheApp { #expect(forbiddenCalls(in: line, path: file).isEmpty) }
}

@Test(arguments: [
    "try await filer.renameFolder(id, to: name)", "func renameFolder(_ id: FolderID)", "undoFolderRename(id)",
    "renameExclusively(a, b)", "let isRenamed = true", "text.prefix(20) // truncated", "UInt8(truncatingIfNeeded: x)",
    "FileHandle.standardError.write(Data())", "try FileHandle(forReadingFrom: url)", "handle.write(contentsOf: data)",
    "items.remove(at: 0)", "ids.remove(id)", "items\n    .remove(id)", "mutating func remove(_ id: DocumentID) {}",
    "fdopendir(descriptor)", "open(path, O_RDONLY | O_NOFOLLOW)", "try url.resourceValues(forKeys: [.nameKey])",
    "struct Printer: TextOutputStream {}", "library.removeAll()", "try store.moveExclusively(from: a, to: b)", "createDirectory(url)",
])
func allowsOtherNames(line: String) {
    #expect(forbiddenCalls(in: line, path: "App/AppModel.swift").isEmpty)
}

@Test func allowsOneExclusiveRenameInOneFile() {
    let call = "renamex_np(a, b, UInt32(RENAME_EXCL))"
    #expect(forbiddenCalls(in: call, path: fileThatMoves).isEmpty)
    #expect(forbiddenCalls(in: "\(call); \(call)", path: fileThatMoves) == ["renamex_np"])
    #expect(forbiddenCalls(in: "\(call); moveItem(a)", path: fileThatMoves) == ["moveItem"])
    #expect(forbiddenCalls(in: call, path: "App/CoordinatedFileStore.swift") == ["renamex_np"])
    #expect(forbiddenCalls(in: "moveItem(a)", path: "App/ModelDownloader.swift") == ["moveItem"])
}

@Test func requiresThePackagesButNotTheApp() throws {
    let root = URL.temporaryDirectory.appending(path: "DocumentSafetyTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func add(_ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("// empty".utf8).write(to: file)
    }
    for folder in ["OpenDMS/Sources/OpenDMSCore", "OpenDMS/Sources/OpenDMSPlatform", "OpenDMSMLX/Sources"] {
        #expect(throws: SourceFile.Missing(folder: "Packages/\(folder)")) { try SourceFile.all(in: root) }
        try add("Packages/\(folder)/Deeper/A.swift")
    }
    #expect(try SourceFile.all(in: root).count == 3)
    try add("App/B.swift")
    #expect(try SourceFile.all(in: root).map(\.path).contains("App/B.swift"))
}
