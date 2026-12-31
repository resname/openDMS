import Foundation

/// Finds a date in recognized text.
///
/// Whatever could also be part of a longer number, or a date that was torn apart or misread,
/// does not count. The document then goes to review, which is better than a wrong date.
public enum DateNotations {
    /// Whether the text contains the date in a common German, English or ISO notation, on one line.
    ///
    /// - Day before month: `03/04/2026` is 3 April.
    /// - A year with two digits counts only in the form `14.03.26`, only from 1950 to 2049, and
    ///   not after a label such as `Nr.`.
    public static func occurs(_ date: CalendarDate, in text: String) -> Bool {
        let text = text.foldedForComparison
        let twoDigits = String(date.iso.suffix(2))
        // `1 4.03.2026` and `l 4.03.2026` can be a 14.
        let day = date.day < 10 ? "(?:0\(date.day)|(?<!\\b[1-3li]\\h{1,2})\(date.day))" : twoDigits
        let month = date.month < 10 ? "0?\(date.month)" : "\(date.month)"
        let names = monthNames[date.month - 1]
        let year = String(date.year)

        var patterns = numeric(day: day, month: month, isoMonthAndDay: String(date.iso.suffix(5)), year: year)
        patterns.append("\(day)(?:\\.|st|nd|rd|th)?\\h{0,2}(?:\(names.all))[.,]?\\h{0,2}\(year)")
        patterns.append("(?:\(names.english))\\.?\\h{1,2}\(day)(?:st|nd|rd|th)?,?\\h{1,2}\(year)")
        if (1950...2049).contains(date.year) {
            let shortYear = String(year.suffix(2))
            // `14.03.20 26` is a year that was torn apart, `14.03.20 14:32` a date with a time.
            let isWhole = ["19", "20"].contains(shortYear) ? "(?!\\h{1,2}[0-9]{2}(?![0-9:]))" : ""
            let before = "(?<![\\p{L}\\p{N}][/-])" + YearFinder.notAfterALabel
            patterns.append("\(before)\(day)\\.\(month)\\.\(shortYear)\(isWhole)(?![/-][\\p{L}\\p{N}])")
        }
        return patterns.contains { text.matches($0, before: notInANumber, after: endOfNumber) }
    }

    /// Whether the text contains any complete date in digits with this year.
    static func occursInADate(year: Int, in foldedText: String) -> Bool {
        let patterns = numeric(
            day: "(?:0?[1-9]|[12][0-9]|3[01])", month: "(?:0?[1-9]|1[0-2])",
            isoMonthAndDay: "(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])", year: String(year))
        return patterns.contains { foldedText.matches($0, before: notInANumber, after: endOfNumber) }
    }

    private static func numeric(day: String, month: String, isoMonthAndDay: String, year: String) -> [String] {
        [
            "\(day)\\.\\h{0,2}\(month)\\.\\h{0,2}\(year)",
            "(?<![\\p{L}\\p{N}]/)\(day)/\(month)/\(year)(?!/[\\p{L}\\p{N}])",
            "(?<![\\p{L}\\p{N}]-)\(day)-\(month)-\(year)(?!-[\\p{L}\\p{N}])",
            "(?<![\\p{L}\\p{N}]-)\(year)-\(isoMonthAndDay)(?!-[\\p{L}\\p{N}])",
        ]
    }

    private static let notInANumber = "(?<![\\p{L}\\p{N}_])(?<![0-9][.,])"
    private static let endOfNumber = "(?![\\p{L}\\p{N}_])(?![.,][0-9])"

    /// As regular expressions, in the form of `foldedForComparison`.
    private static let monthNames: [(all: String, english: String)] = [
        (german: "januar|janner", english: "january|jan"), ("februar|febr", "february|feb"), ("marz|maerz|mrz", "march|mar"),
        ("april", "april|apr"), ("mai", "may"), ("juni", "june|jun"), ("juli", "july|jul"), ("august", "august|aug"),
        ("september", "september|sept|sep"), ("oktober|okt", "october|oct"), ("november", "november|nov"),
        ("dezember|dez", "december|dec"),
    ].map { ("\($0.german)|\($0.english)", $0.english) }
}

extension String {
    /// Without case, diacritics and invisible characters, so `MÄRZ` and `Marz` become the same.
    var foldedForComparison: String {
        var text = self
        text.unicodeScalars.removeAll { $0.properties.generalCategory == .format }
        return text
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "en_US_POSIX"))
            .replacing("ß", with: "ss")
    }

    func matches(_ pattern: String, before: String, after: String) -> Bool {
        range(of: "\(before)(?:\(pattern))\(after)", options: .regularExpression) != nil
    }
}
