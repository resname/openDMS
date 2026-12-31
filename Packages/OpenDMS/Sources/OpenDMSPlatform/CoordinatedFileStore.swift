import CryptoKit
import Foundation
import OpenDMSCore
import UniformTypeIdentifiers

/// The file system behind `FileStore`.
///
/// `moveExclusively` contains the only call of the app that moves a user's document.
/// `DocumentSafetyTests` makes sure of that.
public struct CoordinatedFileStore: FileStore {
    /// `NSFileCoordinator` blocks its thread while other apps finish their work, so it gets
    /// threads of its own instead of those that all Swift tasks share.
    private let queue = DispatchQueue(label: "CoordinatedFileStore", attributes: .concurrent)
    private let renameExclusively: @Sendable (_ source: String, _ target: String) -> Int32

    public init() {
        self.init { source, target in
            renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
    }

    /// - Parameter renameExclusively: Returns 0 or an error number. Replaced in tests.
    init(renameExclusively: @escaping @Sendable (_ source: String, _ target: String) -> Int32) {
        self.renameExclusively = renameExclusively
    }

    // MARK: Looking

    public func list(_ directory: URL) throws -> [FileEntry] {
        try withoutDownloads {
            let names = try Self.names(in: Self.path(of: directory))
            // An item can disappear after its name was read.
            return try names.compactMap { try Self.entry(at: directory.appending(path: $0, directoryHint: .notDirectory)) }
        }
    }

    public func entry(at url: URL) throws -> FileEntry? {
        try withoutDownloads { try Self.entry(at: url) }
    }

    public func sameVolume(_ a: URL, _ b: URL) throws -> Bool {
        func volume(of url: URL) throws -> dev_t {
            var status = stat()
            guard stat(try Self.path(of: url), &status) == 0 else { throw FileStoreError(errno) }
            return status.st_dev
        }
        return try withoutDownloads { try volume(of: a) == volume(of: b) }
    }

    private static func names(in path: String) throws -> [String] {
        guard let status = try status(of: path) else { throw FileStoreError.notFound }
        guard status.isDirectory else { throw FileStoreError.other(ENOTDIR) }
        guard status.isLocal else { throw FileStoreError.notLocal }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileStoreError(errno) }
        guard let stream = fdopendir(descriptor) else {
            let number = errno
            close(descriptor)
            throw FileStoreError(number)
        }
        defer { closedir(stream) }

        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw FileStoreError(errno) }
                return names
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    private static func entry(at url: URL) throws -> FileEntry? {
        guard let status = try status(of: path(of: url)) else { return nil }
        var kind: FileKind?
        var hasConflict = false
        if status.isRegularFile || status.isDirectory {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            do {
                // Neither of the two opens the file. The type of an alias is its own, not
                // that of the original.
                let values = try fresh.resourceValues(forKeys: [.contentTypeKey, .ubiquitousItemHasUnresolvedConflictsKey])
                if status.isRegularFile { kind = values.contentType.flatMap(FileKind.init) }
                hasConflict = values.ubiquitousItemHasUnresolvedConflicts ?? false
            } catch {
                let error = FileStoreError(system: error as NSError)
                if error == .notFound { return nil }
                throw error
            }
        }
        return FileEntry(
            url: url, fileID: status.st_ino, size: status.st_size, modified: status.modified, kind: kind,
            isDirectory: status.isDirectory,
            isHidden: url.lastPathComponent.hasPrefix(".") || status.st_flags & UInt32(UF_HIDDEN) != 0,
            isLocal: status.isLocal, hasConflict: hasConflict)
    }

    /// Describes a link itself. `nil` if nothing is there.
    private static func status(of path: String) throws -> stat? {
        var status = stat()
        if lstat(path, &status) == 0 { return status }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw FileStoreError(errno)
    }

    // MARK: Reading

    public func requestDownload(_ url: URL) throws {
        guard try entry(at: url) != nil else { throw FileStoreError.notFound }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        } catch {
            throw FileStoreError(system: error as NSError)
        }
    }

    public func sha256(of url: URL) async throws -> String {
        try await onOwnThread {
            // The coordinator would download a placeholder, so it must not even be asked.
            guard let status = try Self.status(of: Self.path(of: url)) else { throw FileStoreError.notFound }
            try Self.checkReadable(status)
            return try coordinate { coordinator, error, finish in
                coordinator.coordinate(readingItemAt: url, options: [], error: error) { url in
                    finish(Result { try Self.sha256(ofFileAt: Self.path(of: url)) })
                }
            }
        }
    }

    private static func checkReadable(_ status: stat) throws {
        guard status.isRegularFile else { throw FileStoreError.other(EFTYPE) }
        guard status.isLocal else { throw FileStoreError.notLocal }
    }

    private static func sha256(ofFileAt path: String) throws -> String {
        // Without O_NONBLOCK, opening a pipe would wait forever.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileStoreError(errno) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FileStoreError(errno) }
        try checkReadable(status)

        var hash = SHA256()
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count == 0 { return hash.finalize().map { String(format: "%02x", $0) }.joined() }
            if count > 0 {
                chunk.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            } else if errno != EINTR {
                throw FileStoreError(errno)
            }
        }
    }

    // MARK: Changing

    public func moveExclusively(from: URL, to: URL) async throws {
        _ = try (Self.path(of: from), Self.path(of: to))
        try await onOwnThread {
            try coordinate { coordinator, error, finish in
                coordinator.coordinate(
                    writingItemAt: from, options: .forMoving, writingItemAt: to, options: [], error: error
                ) { source, target in
                    finish(Result {
                        let number = try renameExclusively(Self.path(of: source), Self.pathWithComposedName(of: target))
                        switch number {
                        case 0: coordinator.item(at: source, didMoveTo: target)
                        // Every other way of moving could replace a file.
                        case ENOTSUP, EINVAL: throw FileStoreError.exclusiveRenameUnsupported
                        default: throw FileStoreError(number)
                        }
                    })
                }
            }
        }
    }

    public func createDirectory(_ url: URL) throws {
        try withoutDownloads {
            guard mkdir(try Self.pathWithComposedName(of: url), 0o777) == 0 else { throw FileStoreError(errno) }
        }
    }

    public func flush(_ items: [URL]) async throws {
        try await onOwnThread {
            var last: Int32?, problem: FileStoreError?
            defer { if let last { close(last) } }
            for item in items {
                // Without O_NONBLOCK, opening a pipe would wait forever.
                let descriptor = open(try Self.path(of: item), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else {
                    if errno != ENOENT && errno != ENOTDIR { problem = problem ?? FileStoreError(errno) }
                    continue
                }
                if let last { close(last) }
                last = descriptor
                if fsync(descriptor) != 0 { problem = problem ?? FileStoreError(errno) }
            }
            // `fsync` only hands everything to the disk. This empties the memory of the disk.
            if let last, fcntl(last, F_FULLFSYNC) != 0 { problem = problem ?? FileStoreError(errno) }
            if let problem { throw problem }
        }
    }

    // MARK: Threads and coordination

    private func onOwnThread<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try withoutDownloads(work) }) }
        }
    }

    /// Makes the system refuse to load placeholders for the current thread. Whatever would
    /// need one fails with EDEADLK, which is `.notLocal`.
    private func withoutDownloads<Value>(_ work: () throws -> Value) throws -> Value {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let before = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard before >= 0, setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw FileStoreError(errno) }
        defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, before) }
        return try work()
    }

    /// Runs one coordinated access. Once the accessor has run, its result counts, whatever
    /// the coordinator reports. An error of the coordinator means that it did not run.
    private func coordinate<Value>(
        _ access: (NSFileCoordinator, NSErrorPointer, _ finish: (Result<Value, any Error>) -> Void) -> Void
    ) throws -> Value {
        var result: Result<Value, any Error>?
        var error: NSError?
        access(NSFileCoordinator(), &error) { result = $0 }
        if let result { return try result.get() }
        throw error.map(FileStoreError.init(system:)) ?? .other(EIO)
    }

    // MARK: Paths

    /// Without a slash at the end, which would make the system follow a symbolic link.
    private static func path(of url: URL) throws -> String {
        var path = url.absoluteURL.path(percentEncoded: false)
        // A C string ends at the first null character and would name another file.
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else { throw FileStoreError.other(EINVAL) }
        while path.utf8.count > 1, path.utf8.last == UInt8(ascii: "/") { path.unicodeScalars.removeLast() }
        return path
    }

    /// File URLs decompose names. This gives a new item the composed name that was asked
    /// for. The folders before it exist already and keep their form.
    private static func pathWithComposedName(of url: URL) throws -> String {
        let path = try path(of: url).unicodeScalars
        guard let slash = path.lastIndex(of: "/") else { throw FileStoreError.other(EINVAL) }
        let name = String(path[path.index(after: slash)...])
        return String(path[...slash]) + name.precomposedStringWithCanonicalMapping
    }
}

extension FileStoreError {
    /// - Parameter number: An `errno` of any call. What EINVAL and ENOTSUP mean depends on it.
    init(_ number: Int32) {
        self = switch number {
        case EEXIST: .nameTaken
        case ENOENT: .notFound
        case ENOSPC, EDQUOT: .noSpace
        case EPERM, EACCES: .accessLost
        case EDEADLK: .notLocal
        default: .other(number)
        }
    }

    /// Translates an error of Foundation, for example of `NSFileCoordinator`. The first
    /// known one in the chain of causes counts.
    init(system error: NSError) {
        var next: NSError? = error
        while let current = next {
            if let known = Self.known(current) {
                self = known
                return
            }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        self = .other(error.domain == NSCocoaErrorDomain ? Int32(clamping: error.code) : EIO)
    }

    private static func known(_ error: NSError) -> FileStoreError? {
        if error.domain == NSPOSIXErrorDomain { return FileStoreError(Int32(clamping: error.code)) }
        guard error.domain == NSCocoaErrorDomain else { return nil }
        return switch CocoaError.Code(rawValue: error.code) {
        case .fileNoSuchFile, .fileReadNoSuchFile: .notFound
        case .fileReadNoPermission, .fileWriteNoPermission: .accessLost
        case .fileWriteOutOfSpace: .noSpace
        case .fileWriteFileExists: .nameTaken
        case .ubiquitousFileUnavailable, .ubiquitousFileUbiquityServerNotAvailable: .notLocal
        case .userCancelled: .other(ECANCELED)
        default: nil
        }
    }
}

private extension FileKind {
    /// Exact types, because for example some camera formats are kinds of TIFF.
    init?(_ type: UTType) {
        switch type {
        case .pdf: self = .pdf
        case .jpeg: self = .jpeg
        case .png: self = .png
        case .heic, .heif: self = .heic
        case .tiff: self = .tiff
        default: return nil
        }
    }
}

extension stat {
    var isRegularFile: Bool { st_mode & S_IFMT == S_IFREG }
    var isDirectory: Bool { st_mode & S_IFMT == S_IFDIR }
    var isLocal: Bool { st_flags & UInt32(SF_DATALESS) == 0 }
    var modified: Date {
        Date(timeIntervalSince1970: Double(st_mtimespec.tv_sec) + Double(st_mtimespec.tv_nsec) / 1_000_000_000)
    }
}
