@testable import OpenDMSCore
import OpenDMSSamples
import Testing

// The patterns need much more time for a long line, so there is a limit that no letter comes near.

private let today = CalendarDate(iso: "2026-12-31")!

private func reasons(_ text: String) -> [ReviewReason] {
    let folder = Folder(id: FolderID(), path: "B", fileID: nil, details: "", subfolderPerYear: true, isActive: true)
    let metadata = DocumentMetadata(
        documentType: "Brief", sender: "Musterhaus Versicherung AG", date: CalendarDate(iso: "2026-03-14"), referenceYear: 2025,
        title: "", tags: [])
    return DocumentChecker().reasons(for: CheckInput(
        suggestion: Suggestion(metadata: metadata, folderName: "B", suggestedFolder: nil), folder: folder, text: text,
        today: today, sameSenderAndType: .none, duplicateOf: nil, hasConflict: false))
}

private let letter = "Musterhaus Versicherung AG\nDatum: 14.03.2026\nBescheid fur das Jahr 2025 uber die Beitrage Ihrer Versicherung\n"

@Suite(.timeLimit(.minutes(1))) struct CheckLimitTests {
    /// Each of them kept the checks busy for more than a minute.
    @Test(arguments: [
        String(repeating: "a", count: 32_000) + " 14.03.2026",
        String(repeating: "14.03.2026 ", count: 3000),
        "a" + String(repeating: "\u{301}", count: 32_000) + String(repeating: "b", count: 32_000) + " 14.03.2026",
    ])
    func asksAboutTextWithoutAnEnd(line: String) { #expect(reasons(letter + line) == [.checksIncomplete]) }

    @Test func checksEverythingUpToTheLimit() {
        func words(_ count: Int) -> String { String(String(repeating: "wort ", count: 500).prefix(count - 1)) + "x" }
        #expect(reasons(letter) == [])
        #expect(reasons(letter + words(2000)) == [])
        #expect(reasons(letter + words(2001)) == [.checksIncomplete])
        #expect(reasons(letter + String(repeating: "a", count: 500)) == [])
        #expect(reasons(letter + String(repeating: "a", count: 501)) == [.checksIncomplete])
    }

    /// So the limit has changed nothing about what was measured.
    @Test func noLetterComesNearTheLimit() throws {
        for part in EvaluationSet.Part.allCases {
            for document in try EvaluationSet.load(part).documents {
                for line in document.pages.joined(separator: "\n").split(whereSeparator: \.isNewline) {
                    #expect(line.utf16.count <= DocumentChecker.longestLine / 4, "\(document.id)")
                    #expect(line.split(whereSeparator: \.isWhitespace).allSatisfy { $0.utf16.count <= DocumentChecker.longestWord / 4 }, "\(document.id)")
                }
            }
        }
    }

    /// Nobody waits for the rest of a long document then.
    @Test func stopsWhenItIsCancelled() async {
        let found = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return DateOfIssue.mentions(in: letter, today: today).count
        }.value
        #expect(found == 0 && DateOfIssue.mentions(in: letter, today: today).count == 1)
    }
}
