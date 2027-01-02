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
            sender: sender(from: answer.sender),
            date: date(from: answer.date),
            referenceYear: Int(answer.referenceYear.onOneLine).flatMap { plausibleYears.contains($0) ? $0 : nil },
            title: answer.title.onOneLine,
            tags: Array(answer.tags.map(\.onOneLine).filter { !$0.isEmpty }.prefix(maxTags)))
        return Suggestion(
            metadata: metadata,
            folderName: folderName,
            suggestedFolder: folderName == nil ? answer.suggestedFolder.onOneLine.nilIfEmpty : nil)
    }

    /// Without an address: everything from the first part with a digit after a comma.
    private static func sender(from answer: String) -> String? {
        let text = answer.onOneLine
        if wordsForNothing.contains(text.lowercased().trimmingCharacters(in: .punctuationCharacters)) { return nil }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let name = [parts[0]] + parts.dropFirst().prefix { !$0.contains(where: \.isNumber) }
        return name.joined(separator: ",").trimmingCharacters(in: [" ", ","]).nilIfEmpty
    }

    /// What small models write into a field that should be empty.
    private static let wordsForNothing: Set = [
        "", "n/a", "none", "null", "empty", "unknown", "not specified", "not available", "unbekannt", "keine", "keiner", "kein absender",
        "nicht angegeben", "nicht bekannt",
    ]

    /// The configured name, exactly as given, or nil for "no folder". Names are compared as the model
    /// sees them, on one line. Also nil if two folders look the same to it.
    private static func folder(named answer: String, in folderNames: [String]) throws -> String? {
        let wanted = answer.onOneLine.precomposedStringWithCanonicalMapping
        if wanted == PromptBuilder.noFolder { return nil }
        let names = folderNames.filter { $0.onOneLine.precomposedStringWithCanonicalMapping == wanted }
        guard let name = names.first else { throw ClassifierError.invalidAnswer }
        return names.allSatisfy { $0 == name } ? name : nil
    }

    /// Reads `YYYY-MM-DD`, and what small models copy from the document instead, as long as only
    /// one day can be meant.
    private static func date(from answer: String) -> CalendarDate? {
        let text = answer.onOneLine.foldedForComparison
        var date: CalendarDate?
        if let match = text.wholeMatch(of: /([0-9]{4})([\/.-]?)([0-9]{1,2})\2([0-9]{1,2})(?:t[0-9:.]+z?)?/),
           !match.2.isEmpty || text.count == 8 {
            date = calendarDate(match.1, match.3, match.4)
        } else if let match = text.wholeMatch(of: /([0-9]{1,2})\/([0-9]{1,2})\/([0-9]{4})/) {
            // English documents can have the month first.
            if match.1 == match.2 || Int(match.1) ?? 0 > 12 { date = calendarDate(match.3, match.2, match.1) }
        } else if let found = DateNotations.all(in: text).first,
                  text[..<found.range.lowerBound].isEmpty, ["", "."].contains(text[found.range.upperBound...]),
                  text.contains(/[0-9]{4}\.?$/) {
            date = found.date
        }
        return date.flatMap { plausibleYears.contains($0.year) ? $0 : nil }
    }

    private static func calendarDate(_ year: Substring, _ month: Substring, _ day: Substring) -> CalendarDate? {
        guard let year = Int(year), let month = Int(month), let day = Int(day) else { return nil }
        return CalendarDate(year: year, month: month, day: day)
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
