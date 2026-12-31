import Foundation

public enum AnswerParser {
    private static let plausibleYears = 1900...2100
    private static let maxTags = 3

    /// Turns a raw answer into a suggestion. Unusable values become missing.
    ///
    /// - Throws: `ClassifierError.invalidAnswer` if the folder is neither one of
    ///   `folderNames` nor `PromptBuilder.noFolder`.
    public static func parse(_ answer: ClassificationAnswer, folderNames: [String]) throws -> Suggestion {
        let folderName = try folder(named: answer.folder, in: folderNames)
        let metadata = DocumentMetadata(
            documentType: answer.documentType.onOneLine,
            sender: answer.sender.onOneLine.nilIfEmpty,
            date: date(from: answer.date),
            referenceYear: Int(answer.referenceYear.onOneLine).flatMap { plausibleYears.contains($0) ? $0 : nil },
            title: answer.title.onOneLine,
            tags: Array(answer.tags.map(\.onOneLine).filter { !$0.isEmpty }.prefix(maxTags)))
        return Suggestion(
            metadata: metadata,
            folderName: folderName,
            suggestedFolder: folderName == nil ? answer.suggestedFolder.onOneLine.nilIfEmpty : nil)
    }

    /// The configured name, exactly as given, or nil for "no folder". Names are compared as the model
    /// sees them, on one line. Also nil if two folders look the same to it.
    private static func folder(named answer: String, in folderNames: [String]) throws -> String? {
        let wanted = answer.onOneLine.precomposedStringWithCanonicalMapping
        if wanted == PromptBuilder.noFolder { return nil }
        let names = folderNames.filter { $0.onOneLine.precomposedStringWithCanonicalMapping == wanted }
        guard let name = names.first else { throw ClassifierError.invalidAnswer }
        return names.allSatisfy { $0 == name } ? name : nil
    }

    /// Reads `YYYY-MM-DD`, and the German `DD.MM.YYYY` that small models write at times.
    private static func date(from answer: String) -> CalendarDate? {
        let text = answer.onOneLine
        var date = CalendarDate(iso: text)
        if let match = text.wholeMatch(of: /([0-9]{1,2})\.([0-9]{1,2})\.([0-9]{4})/),
           let day = Int(match.1), let month = Int(match.2), let year = Int(match.3) {
            date = CalendarDate(year: year, month: month, day: day)
        }
        return date.flatMap { plausibleYears.contains($0.year) ? $0 : nil }
    }
}

extension String {
    /// Line breaks and runs of white space become one space; none at either end.
    var onOneLine: String {
        split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    fileprivate var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
