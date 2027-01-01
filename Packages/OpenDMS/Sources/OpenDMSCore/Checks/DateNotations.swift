import Foundation

/// Finds a date in recognized text.
///
/// Whatever could also be part of a longer number, or a date that was torn apart or misread,
/// does not count. The document then goes to review, which is better than a wrong date.
public enum DateNotations {
    /// Whether the text contains the date in a common German, English or ISO notation.
    ///
    /// - Day before month: `03/04/2026` is 3 April.
    /// - The date is on one line. Only between a month's name and the year may a line end.
    /// - A year with two digits counts only in the form `14.03.26`, only from 1950 to 2049, and
    ///   not after a label such as `Nr.`.
    public static func occurs(_ date: CalendarDate, in text: String) -> Bool {
        guard YearFinder.supportedYears.contains(date.year) else { return false }
        let text = text.foldedForComparison
        let twoDigits = String(date.iso.suffix(2))
        // `1 4.03.2026` and `l 4.03.2026` can be a 14.
        let day = date.day < 10 ? "(?:0\(date.day)|(?<!\\b[1-3li]\\h{1,2})\(date.day))" : twoDigits
        let month = date.month < 10 ? "0?\(date.month)" : "\(date.month)"
        let names = monthNames[date.month - 1]
        let year = String(date.year)

        var patterns = numeric(day: day, month: month, isoMonthAndDay: String(date.iso.suffix(5)), year: year)
        let dayAndName = "\(day)(?:\\.|st|nd|rd|th)?\\h{0,2}(?:\(names.all))[.,]?\\h{0,2}"
        patterns.append("\(startOfNumber)\(dayAndName)\(year)\(endAfterYear)")
        patterns.append("\(startOfNumber)\(dayAndName)\\R\\h{0,2}\(year)\(YearFinder.after(date.year))")
        patterns.append("\(startOfNumber)(?:\(names.english))\\.?\\h{1,2}\(day)(?:st|nd|rd|th)?,?\\h{1,2}\(year)\(endOfNumber)")
        if (1950...2049).contains(date.year) { patterns += short(day: day, month: month, year: String(year.suffix(2))) }
        return patterns.contains(where: text.matches)
    }

    /// All complete dates in one line that was folded for comparison, in their order.
    static func all(in line: String) -> [(date: CalendarDate, range: Range<String.Index>)] {
        var found: [(date: CalendarDate, range: Range<String.Index>)] = []
        func add(_ day: Substring, _ month: Int?, _ year: Substring, _ range: Range<String.Index>) {
            guard let day = Int(day), let month, var number = Int(year) else { return }
            if year.count == 2 { number += number < 50 ? 2000 : 1900 }
            guard let date = CalendarDate(year: number, month: month, day: day), occurs(date, in: line) else { return }
            found.append((date, range))
        }
        func month(_ name: Substring) -> Int? {
            monthNames.firstIndex { String(name).matches("^(?:\($0.all))$") }.map { $0 + 1 }
        }
        for match in line.matches(of: /([0-9]{1,2})\.\h{0,2}([0-9]{1,2})\.\h{0,2}([0-9]{4}|[0-9]{2})(?![0-9])/) {
            add(match.1, Int(match.2), match.3, match.range)
        }
        for match in line.matches(of: /([0-9]{1,2})([\/-])([0-9]{1,2})\2([0-9]{4})(?![0-9])/) {
            add(match.1, Int(match.3), match.4, match.range)
        }
        for match in line.matches(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})(?![0-9])/) {
            add(match.3, Int(match.2), match.1, match.range)
        }
        for match in line.matches(of: /([0-9]{1,2})(?:\.|st|nd|rd|th)?\h{0,2}([a-z]{3,9})[.,]?\h{0,2}([0-9]{4})(?![0-9])/) {
            add(match.1, month(match.2), match.3, match.range)
        }
        for match in line.matches(of: /([a-z]{3,9})\.?\h{1,2}([0-9]{1,2})(?:st|nd|rd|th)?,?\h{1,2}([0-9]{4})(?![0-9])/) {
            add(match.2, month(match.1), match.3, match.range)
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Whether the text contains any complete date in digits with this year.
    static func occursInADate(year: Int, in foldedText: String) -> Bool {
        let patterns = numeric(
            day: "(?:0?[1-9]|[12][0-9]|3[01])", month: "(?:0?[1-9]|1[0-2])",
            isoMonthAndDay: "(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])", year: String(year))
        return patterns.contains(where: foldedText.matches)
    }

    private static func numeric(day: String, month: String, isoMonthAndDay: String, year: String) -> [String] {
        [
            "\(day)\\.\\h{0,2}\(month)\\.\\h{0,2}\(year)\(endAfterYear)",
            "(?<![\\p{L}\\p{N}]/)\(day)/\(month)/\(year)\(endAfterYear)(?!/[\\p{L}\\p{N}])",
            "(?<![\\p{L}\\p{N}]-)\(day)-\(month)-\(year)\(endAfterYear)(?!-[\\p{L}\\p{N}])",
            // Also with a time, as in `2026-03-14T10:00`.
            "(?<![\\p{L}\\p{N}]-)\(year)-\(isoMonthAndDay)(?:\(endOfNumber)(?!-[\\p{L}\\p{N}])|(?=t[0-9]{2}:[0-9]{2}))",
        ].map { startOfNumber + $0 }
    }

    /// With a year of two digits.
    private static func short(day: String, month: String, year: String) -> [String] {
        // `14.03.20 26` is a year that was torn apart, `14.03.20 14:32` a date with a time.
        let isWhole = ["19", "20"].contains(year) ? "(?!\\h{1,2}[0-9]{2}(?![0-9:]))" : ""
        let date = "\(startOfNumber)(?<![\\p{L}\\p{N}][/-])\(day)\\.\(month)\\.\(year)"
            + "\(endOfNumber)\(isWhole)(?![/-][\\p{L}\\p{N}])"
        return [
            YearFinder.notAfterALabel + date,
            // Alone on its line it does not belong to a label above, unless that ends with a colon.
            "(?<=[\\r\\n]\\h{0,2})(?<!:\\s{0,3})\(date)(?=\\h{0,2}(?:[\\r\\n]|\\z))",
        ]
    }

    private static let startOfNumber = "(?<![\\p{L}\\p{N}_])(?<![0-9][.,])"
    private static let endOfNumber = "(?![\\p{L}\\p{N}_])(?![.,][0-9])"
    /// After four digits a missing space is harmless, as in `14.03.2026um`, but not in `14.03.2026A7`.
    private static let endAfterYear = "(?![\\p{N}_])(?!\\p{L}+[\\p{N}/-])(?![.,][0-9])"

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
        withoutInvisibleCharacters
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "en_US_POSIX"))
            .replacing("ß", with: "ss")
    }

    /// For example soft hyphens.
    var withoutInvisibleCharacters: String {
        var text = self
        text.unicodeScalars.removeAll { $0.properties.generalCategory == .format }
        return text
    }

    var isASCII: Bool { utf8.allSatisfy { $0 < 128 } }

    func matches(_ pattern: String) -> Bool { range(of: pattern, options: .regularExpression) != nil }
}
