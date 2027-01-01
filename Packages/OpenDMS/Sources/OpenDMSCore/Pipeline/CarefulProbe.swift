import Foundation
import Synchronization

/// Remembers which file is being parsed, so that one that crashes the parser does not end the app at every
/// start. After three attempts without an end, such a file counts as damaged and is not parsed anymore,
/// unless it changes.
struct CarefulProbe: ReadabilityProbe {
    private static let maximumAttempts = 3

    let base: any ReadabilityProbe
    let files: any FileStore
    let store: any Store

    func opens(_ url: URL, as kind: FileKind, beforeParsing: @Sendable () throws -> Void) async throws -> Bool {
        guard let file = try files.entry(at: url) else { throw FileStoreError.notFound }
        if try store.openings(of: file) >= Self.maximumAttempts { return false }
        let isNoted = Mutex(false)
        // Earlier attempts do not matter anymore once one has come to an end.
        func end() throws { if isNoted.withLock({ $0 }) { try store.forgetOpenings(of: file) } }
        let opens: Bool
        do {
            opens = try await base.opens(url, as: kind) {
                _ = try store.countOpening(of: file)
                isNoted.withLock { $0 = true }
                try beforeParsing()
            }
        } catch {
            try end()
            throw error
        }
        try end()
        return opens
    }
}
