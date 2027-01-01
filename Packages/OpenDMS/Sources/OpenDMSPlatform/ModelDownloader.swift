import CryptoKit
import Foundation
import Synchronization

public enum DownloadError: Error, Equatable {
    /// The file with this path is not the pinned one. It was thrown away.
    case checksumMismatch(String)
    /// `needed` includes a reserve of 20 %.
    case notEnoughDiskSpace(needed: Int64)
    case http(Int)
    /// This model is being downloaded already, by this app or by another process.
    case alreadyRunning
}

/// What a model takes up on the disk.
public struct StoredModel: Sendable {
    public let model: LocalModel
    public let size: Int64
    /// False for the rest of an unfinished download.
    public let isComplete: Bool
}

/// Loads models from Hugging Face into `root/<repository>/<revision>`.
///
/// A file is written to `<name>.partial` and gets its real name only after it is safely on
/// the disk and its SHA-256 matched. An interrupted download leaves the partial file, and the
/// next call asks the server for the rest. Because the revision is pinned, the rest always fits.
///
/// Hugging Face redirects large files to a content delivery network. The checksum
/// protects the content wherever it comes from.
///
/// A download is gigabytes, so only the user starts one. Nothing in openDMS calls `download`
/// on its own.
public actor ModelDownloader {
    private let root: URL
    private let session: URLSession
    private let freeDiskSpace: @Sendable (URL) throws -> Int64

    /// - Parameter freeDiskSpace: The free bytes on the volume of a folder. Replaced in tests.
    public init(
        root: URL, session: URLSession,
        freeDiskSpace: @escaping @Sendable (URL) throws -> Int64 = ModelDownloader.freeSpace(at:)
    ) {
        self.root = root
        self.session = session
        self.freeDiskSpace = freeDiskSpace
    }

    public func directory(for model: LocalModel) -> URL {
        root.appending(path: model.repository).appending(path: model.revision, directoryHint: .isDirectory)
    }

    /// Checks names and sizes, not checksums. See `LocalModel.isComplete(in:)`.
    public func isComplete(_ model: LocalModel) -> Bool {
        model.isComplete(in: directory(for: model))
    }

    /// Loads what is missing. If the task is cancelled, the bytes so far stay for the next call.
    ///
    /// - Parameter progress: Called with the share of all bytes, from 0 to 1, on any thread.
    /// - Returns: The folder with the complete model.
    /// - Throws: `DownloadError`, `CancellationError`, or the error of the connection or the
    ///   disk. After every error, the next call continues with what is there and intact.
    public func download(
        _ model: LocalModel, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let directory = directory(for: model)
        guard !isComplete(model) else {
            progress(1)
            return directory
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let folder = try Self.check(open(directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        defer { close(folder) }
        // Before looking at the files, because another download may have ended just now.
        try Self.lock(folder)
        let needed = neededSpace(for: model, in: directory)
        guard try freeDiskSpace(directory) >= needed else {
            throw DownloadError.notEnoughDiskSpace(needed: needed)
        }
        do {
            try await loadMissingFiles(of: model, into: directory, progress: progress)
        } catch where Self.meansFullDisk(error) {
            throw DownloadError.notEnoughDiskSpace(needed: neededSpace(for: model, in: directory))
        }
        progress(1)
        return directory
    }

    private func neededSpace(for model: LocalModel, in directory: URL) -> Int64 {
        let missingBytes = model.files.filter { !$0.isComplete(in: directory) }.reduce(0) { sum, file in
            sum + file.size - min(partialFile(of: file, in: directory).fileSize ?? 0, file.size)
        }
        return Int64((Double(missingBytes) * 1.2).rounded(.up))
    }

    private func loadMissingFiles(
        of model: LocalModel, into directory: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let missing = model.files.filter { !$0.isComplete(in: directory) }
        let total = model.totalSize
        var finished = total - missing.reduce(0) { $0 + $1.size }
        for file in missing {
            let before = finished
            try await load(file, of: model, into: directory) { received in
                progress(Double(before + received) / Double(total))
            }
            finished += file.size
        }
    }

    private func load(
        _ file: ModelFile, of model: LocalModel, into directory: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let partial = partialFile(of: file, in: directory)
        var offset = partial.fileSize ?? 0
        if offset > file.size {
            try FileManager.default.removeItem(at: partial)
            offset = 0
        }
        if offset < file.size {
            var request = URLRequest(url: address(of: file, in: model), cachePolicy: .reloadIgnoringLocalCacheData)
            // Compressed answers would make the byte range meaningless.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            try await FileReceiver(file: partial, offset: offset, size: file.size, progress: progress)
                .receive(request, with: session)
        }

        let size = partial.fileSize ?? 0
        // Ended early without an error. The bytes so far are kept.
        if size < file.size { throw URLError(.networkConnectionLost) }
        try Self.flush(partial)
        guard size == file.size, try Self.sha256(of: partial) == file.sha256 else {
            try FileManager.default.removeItem(at: partial)
            throw DownloadError.checksumMismatch(file.path)
        }
        let target = directory.appending(path: file.path)
        // Only a damaged file can be here, because complete files are not loaded again.
        if target.fileSize != nil { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: partial, to: target)
    }

    private func partialFile(of file: ModelFile, in directory: URL) -> URL {
        directory.appending(path: Self.partialName(of: file))
    }

    private static func partialName(of file: ModelFile) -> String { file.path + ".partial" }

    private func address(of file: ModelFile, in model: LocalModel) -> URL {
        URL(string: "https://huggingface.co/")!
            .appending(path: "\(model.repository)/resolve/\(model.revision)/\(file.path)")
    }

    // MARK: Models on the disk

    /// The models of which something is on the disk, complete or not.
    public func storedModels(of catalog: [LocalModel] = ModelCatalog.all) -> [StoredModel] {
        catalog.compactMap { model -> StoredModel? in
            guard let folder = try? openFolder(of: model) else { return nil }
            defer { close(folder) }
            let size = Self.names(of: model).reduce(Int64(0)) { sum, name in
                var info = stat()
                guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG
                else { return sum }
                return sum + Int64(info.st_size)
            }
            return size > 0 ? StoredModel(model: model, size: size, isComplete: isComplete(model)) : nil
        }
    }

    /// Deletes the files of a model, and nothing that the catalog does not name. The empty
    /// folder stays. Only `ModelManager.removeFiles` may call this, because the model must not
    /// be in use.
    ///
    /// - Throws: `DownloadError.alreadyRunning` while the model is downloaded, or a `POSIXError`.
    func remove(_ model: LocalModel) throws {
        guard let folder = try openFolder(of: model) else { return }
        defer { close(folder) }
        try Self.lock(folder)
        for name in Self.names(of: model) where unlinkat(folder, name, 0) != 0 && errno != ENOENT {
            throw Self.systemError(errno)
        }
    }

    private static func names(of model: LocalModel) -> [String] {
        model.files.flatMap { [$0.path, partialName(of: $0)] }
    }

    /// Fails if a part of the way from `root` is a symbolic link, which could lead to files
    /// that are not ours.
    ///
    /// - Returns: A descriptor that the caller has to close. Nil if there is no such folder.
    private func openFolder(of model: LocalModel) throws -> Int32? {
        do {
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
            let top = try Self.check(open(root.path(percentEncoded: false), flags))
            defer { close(top) }
            return try Self.check(openat(top, "\(model.repository)/\(model.revision)", flags | O_NOFOLLOW_ANY))
        } catch POSIXError.ENOENT {
            return nil
        }
    }

    // MARK: System calls

    /// Two downloads would write to the same partial files. The lock of the system also covers
    /// other processes, and it ends with a process that crashes.
    ///
    /// - Parameter folder: An open folder. Closing it ends the lock.
    private static func lock(_ folder: Int32) throws {
        guard flock(folder, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? DownloadError.alreadyRunning : systemError(errno)
        }
    }

    private static func check(_ descriptor: Int32) throws -> Int32 {
        guard descriptor >= 0 else { throw systemError(errno) }
        return descriptor
    }

    private static func systemError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Foundation wraps the error of the system in one of its own.
    private static func meansFullDisk(_ error: any Error) -> Bool {
        var next: NSError? = error as NSError
        while let error = next {
            if error.domain == NSPOSIXErrorDomain, [ENOSPC, EDQUOT].contains(Int32(error.code)) { return true }
            if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Without this, a power failure could leave a file with its final name and size, but
    /// without its content, and nothing would check it again.
    private static func flush(_ file: URL) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        try handle.synchronize()
        // The line above only hands everything to the disk. This empties the memory of the
        // disk. Not every volume can do it, and then the line above has to be enough.
        _ = fcntl(handle.fileDescriptor, F_FULLFSYNC)
    }

    private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var isAtEnd = false
        while !isAtEnd {
            try Task.checkCancellation()
            // Without the pool, the chunks of a whole model would pile up in memory.
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else {
                    isAtEnd = true
                    return
                }
                hash.update(data: chunk)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// What an app can use for something that the user asked for.
    public static func freeSpace(at directory: URL) throws -> Int64 {
        let values = try directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return freeSpace(
            withPurgeable: values.volumeAvailableCapacityForImportantUsage,
            withoutPurgeable: values.volumeAvailableCapacity)
    }

    /// - Parameter withPurgeable: Includes what the system would delete to make room. Missing
    ///   or 0 if the volume does not support this.
    static func freeSpace(withPurgeable: Int64?, withoutPurgeable: Int?) -> Int64 {
        if let withPurgeable, withPurgeable > 0 { return withPurgeable }
        return Int64(withoutPurgeable ?? 0)
    }
}

/// Writes the body of one response to a file as it arrives, but never more than the expected
/// size. Whether these are the right bytes is for the checksum to decide.
///
/// The session calls the delegate methods of a task one after the other, so `handle`
/// and `received` need no lock.
private final class FileReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Completion {
        var continuation: CheckedContinuation<Void, any Error>?
        var result: Result<Void, any Error>?
    }

    private let file: URL
    private let size: Int64
    private let progress: @Sendable (Int64) -> Void
    private var received: Int64
    private var handle: FileHandle?
    private var failure: (any Error)?
    private let completion = Mutex(Completion())

    init(file: URL, offset: Int64, size: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.size = size
        received = offset
        self.progress = progress
    }

    /// Returns when the file is closed, also after an error or a cancellation.
    func receive(_ request: URLRequest, with session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let early = completion.withLock { completion in
                        completion.continuation = continuation
                        return completion.result
                    }
                    if let early { continuation.resume(with: early) } else { task.resume() }
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try open(for: response)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    private func open(for response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let start: Int64
        switch response.statusCode {
        case 200: start = 0  // The whole file, even if only the rest was asked for.
        case 206:
            guard response.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(received)-") == true
            else { throw URLError(.badServerResponse) }
            start = received
        default:
            throw DownloadError.http(response.statusCode)
        }
        // Something else than the file, such as a login page, must not cost the bytes so far.
        // The length of a compressed answer says nothing. A negative one stands for unknown.
        let length = response.expectedContentLength
        let isPlain = [nil, "identity"].contains(response.value(forHTTPHeaderField: "Content-Encoding"))
        guard !isPlain || length < 0 || length == size - start else {
            throw URLError(.badServerResponse)
        }
        received = start
        if file.fileSize == nil { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        self.handle = handle
        try handle.truncate(atOffset: UInt64(received))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, received < size, let handle else { return }
        do {
            let fitting = data.prefix(Int(min(Int64(data.count), size - received)))
            try handle.write(contentsOf: fitting)
            received += Int64(fitting.count)
            progress(received)
            if fitting.count < data.count { dataTask.cancel() }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        try? handle?.close()
        // With all bytes there, it does not matter how the connection ended.
        let problem = failure ?? (received == size ? nil : error)
        let result: Result<Void, any Error> = if let problem { .failure(problem) } else { .success(()) }
        let continuation = completion.withLock { completion in
            completion.result = result
            return completion.continuation
        }
        continuation?.resume(with: result)
    }
}
