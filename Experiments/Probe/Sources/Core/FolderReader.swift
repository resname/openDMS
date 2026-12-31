import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads a folder without ever changing it and without causing a download.
enum FolderReader {
    /// Stops this process from downloading placeholders by accident. It must run
    /// before any file is touched. Returns an error text if it did not work.
    static func switchOffAutomaticDownloads() -> String? {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        guard setiopolicy_np(type, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            return "setiopolicy_np: errno \(errno)"
        }
        let policy = getiopolicy_np(type, IOPOL_SCOPE_PROCESS)
        return policy == IOPOL_MATERIALIZE_DATALESS_FILES_OFF ? nil : "policy is \(policy)"
    }

    /// Identifies the folder across launches, also after renaming.
    static func id(of folder: URL) throws -> UInt64 {
        guard let status = status(of: folder.path) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return status.st_ino
    }

    static func isInICloudDrive(_ folder: URL) -> Bool {
        (try? folder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
    }

    static func list(_ folder: URL) throws -> Listing {
        let started = Date()
        var entries: [FolderEntry] = []
        var otherItems = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            guard let status = status(of: folder.appending(path: name).path) else { continue }
            if name.hasPrefix(".") || status.st_flags & UInt32(UF_HIDDEN) != 0 {
                // Placeholders of older systems are hidden files. They must not go unnoticed.
                if name.hasSuffix(".icloud") { otherItems += 1 }
                continue
            }
            guard status.st_mode & S_IFMT == S_IFREG, let kind = kind(of: name) else {
                otherItems += 1
                continue
            }
            entries.append(FolderEntry(
                name: name, kind: kind, version: FileVersion(status), isPlaceholder: status.isPlaceholder
            ))
        }
        return Listing(started: started, finished: Date(), entries: entries, otherItems: otherItems)
    }

    /// Reads a file in chunks through a file coordinator. Blocks, so never call it on the main thread.
    static func read(_ request: ReadRequest, in folder: URL) -> ReadOutcome {
        let url = folder.appending(path: request.name)
        // A coordinated read of a placeholder would download it, in another process.
        guard let status = status(of: url.path) else { return .changedMeanwhile }
        guard !status.isPlaceholder else { return .notOnThisMac }

        var outcome = ReadOutcome.failed("no access")
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &error) { actual in
            outcome = readCoordinated(request, at: actual)
        }
        if let error { return .failed(code(of: error)) }
        return outcome
    }

    /// Domain and number only, because error texts contain file names.
    static func code(of error: any Error) -> String {
        let error = error as NSError
        if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError { return "\(error.domain) \(error.code), \(cause.domain) \(cause.code)" }
        return "\(error.domain) \(error.code)"
    }

    private static func readCoordinated(_ request: ReadRequest, at url: URL) -> ReadOutcome {
        guard let file = OpenFile(path: url.path) else {
            return errno == ENOENT ? .changedMeanwhile : .failed("open: errno \(errno)")
        }
        guard let before = file.status else { return .failed("fstat: errno \(errno)") }
        guard !before.isPlaceholder else { return .notOnThisMac }
        let version = FileVersion(before)
        guard version.inode == request.version.inode,
              request.purpose == .rehash || version == request.version else { return .changedMeanwhile }

        let opens = request.purpose == .rehash || autoreleasepool { file.opens(as: request.kind) }
        var hash = SHA256()
        var total: Int64 = 0
        if opens {
            var chunk = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let count = chunk.withUnsafeMutableBytes { pread(file.descriptor, $0.baseAddress, $0.count, total) }
                if count < 0 {
                    if errno == EINTR { continue }
                    return errno == EDEADLK ? .notOnThisMac : .failed("read: errno \(errno)")
                }
                if count == 0 { break }
                hash.update(data: chunk[..<count])
                total += Int64(count)
            }
        }
        // Whatever was found only counts if the file held still.
        guard let after = file.status, FileVersion(after) == version else { return .changedMeanwhile }
        guard !after.isPlaceholder else { return .notOnThisMac }
        guard opens else { return .doesNotOpen }
        guard total == version.size else { return .changedMeanwhile }
        return .checksum(hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func kind(of name: String) -> FileKind? {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return nil }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .jpeg) { return .jpeg }
        if type.conforms(to: .png) { return .png }
        if type.conforms(to: .heic) || type.conforms(to: .heif) { return .heic }
        if type.conforms(to: .tiff) { return .tiff }
        return nil
    }

    private static func status(of path: String) -> stat? {
        var status = stat()
        return lstat(path, &status) == 0 ? status : nil
    }
}

/// An open file. The PDF and image check reads through the same descriptor as the
/// checksum, so both always see the same file, and large files stay out of memory.
private final class OpenFile {
    let descriptor: Int32

    init?(path: String) {
        descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 { return nil }
    }

    deinit { close(descriptor) }

    var status: stat? {
        var status = stat()
        return fstat(descriptor, &status) == 0 ? status : nil
    }

    func opens(as kind: FileKind) -> Bool {
        guard let size = status?.st_size, size > 0 else { return false }
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, position, count in
                let file = Unmanaged<OpenFile>.fromOpaque(info!).takeUnretainedValue()
                return max(0, pread(file.descriptor, buffer, count, position))
            },
            releaseInfo: { Unmanaged<OpenFile>.fromOpaque($0!).release() }
        )
        let info = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: info.toOpaque(), size: size, callbacks: &callbacks) else {
            info.release()
            return false
        }
        if kind == .pdf {
            guard let document = CGPDFDocument(provider) else { return false }
            return document.numberOfPages > 0 && document.page(at: 1) != nil
        }
        guard let source = CGImageSourceCreateWithDataProvider(provider, nil) else { return false }
        // ImageIO has no useful completeness check: half a JPEG, PNG or HEIC opens as
        // well. Such a file is only noticed when its checksum changes later.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyPixelWidth] != nil
    }
}

private extension stat {
    var isPlaceholder: Bool { st_flags & UInt32(SF_DATALESS) != 0 }
}

private extension FileVersion {
    init(_ status: stat) {
        self.init(
            inode: status.st_ino, size: status.st_size,
            modifiedNanoseconds: Int64(status.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(status.st_mtimespec.tv_nsec)
        )
    }
}
