import Foundation
import OpenDMSCore
import OpenDMSPlatform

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

    /// Opens a folder that `create` has filled, and refuses everything else.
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

    /// A new temporary folder that does not exist yet.
    init(seed: UInt64) {
        root = URL.temporaryDirectory
            .appending(path: "opendms-crashtest-\(seed)-\(UUID().uuidString)", directoryHint: .isDirectory)
        inboxName = seed.isMultiple(of: 2) ? "Inbox" : "Library/_Inbox"
    }

    /// Creates everything and writes the list of all originals.
    func create(documents: Int, seed: UInt64) throws {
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
            _ = try add(
                "Library/\(path)", .configured(id: folder.id.rawValue.uuidString, hasYears: folder.subfolderPerYear))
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
