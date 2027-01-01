import Foundation

extension WaitingFile {
    /// The user need not know of a shorter wait.
    static let patience: TimeInterval = 10 * 60

    func isOverdue(_ now: Date) -> Bool { now.timeIntervalSince(since) >= Self.patience }
}

/// Remembers since when files in the inbox wait, also while the app is closed.
struct WaitingList: Sendable {
    let store: any Store

    /// - Parameters:
    ///   - otherApp: Files that were ready, but could not be read or changed again and again.
    ///   - findings: Has files of which nobody can say whose they are, and documents that nobody can find.
    /// - Returns: Those that wait for iCloud and that the user should see.
    func update(_ scan: ScanResult, otherApp: [FileEntry], _ findings: Intake.Findings, _ now: Date) throws -> [FileEntry] {
        let old = try store.waitingFiles()
        func waiting(_ url: URL, _ fileID: UInt64, _ cause: WaitingFile.Cause) -> WaitingFile {
            let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
            // Some apps make a new file each time they save, and some files get another name while they arrive.
            let known = old.first { $0.cause == cause && $0.fileID == fileID && fileID != 0 }
                ?? old.first { $0.cause == cause && $0.name == name }
            // Somebody can have set the clock back.
            return WaitingFile(name: name, fileID: fileID, cause: cause, since: min(known?.since ?? now, now))
        }
        let inICloud = scan.waitingForICloud.map { (entry: $0, file: waiting($0.url, $0.fileID, .iCloud)) }
        let new = inICloud.map(\.file)
            + (scan.unsettled + otherApp).map { waiting($0.url, $0.fileID, .otherApp) }
            + (scan.unreadable + findings.lost).map { waiting($0, 0, .unreadable) }
            + findings.unclear.map { waiting($0.url, $0.fileID, .unreadable) }
        if new != old { try store.save(new) }
        return inICloud.filter { $0.file.isOverdue(now) }.map(\.entry)
    }
}
