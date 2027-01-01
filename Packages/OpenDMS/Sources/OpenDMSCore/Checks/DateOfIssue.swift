/// Finds out whether a date is probably another one than the day on which the document was issued,
/// for example the day of a treatment or the last day to pay.
///
/// It knows only what is usual on letters, invoices and receipts, and doubts the rest: a document
/// too many in review is better than a wrong date.
public enum DateOfIssue {
    /// Whether the user should look at the date. A date that is not in the text at all is another
    /// problem, which `DateNotations.occurs` finds.
    ///
    /// The first of these that is in the text decides, and must not name two different dates:
    ///
    /// 1. A date with a label such as `Datum:`, or with a place, as in `Bonn, den 12.03.2026`.
    /// 2. A date alone on a line at the top, or in a title such as `Rechnung Nr. 12 vom 12.03.2026`.
    /// 3. A date alone on another line, or with a time, as on a receipt.
    /// 4. The only date that no label marks as something else.
    public static func isDoubtful(_ date: CalendarDate, in text: String) -> Bool {
        let mentions = mentions(in: text)
        guard !mentions.isEmpty else { return false }
        for place in [Mention.Place.marked, .top, .alone, .sentence] {
            let dates = Set(mentions.filter { $0.place == place }.map(\.date))
            if !dates.isEmpty { return dates != [date] }
        }
        return true
    }

    struct Mention {
        enum Place { case marked, top, alone, sentence, markedAsAnother }

        let date: CalendarDate
        let place: Place
    }

    static func mentions(in text: String) -> [Mention] {
        let lines = text.foldedForComparison.split(whereSeparator: \.isNewline).map(String.init)
        let dates = lines.map(DateNotations.all)
        /// Whether a line near this one starts with another date, as in a table.
        func isInColumn(_ index: Int, _ date: CalendarDate) -> Bool {
            (max(0, index - 2)...min(lines.count - 1, index + 2)).contains { other in
                dates[other].first.map { $0.date != date && isBlank(lines[other][..<$0.range.lowerBound]) } ?? false
            }
        }
        // `bis zum 31.12.2045` says nothing about the age of a document.
        let newest = zip(lines, dates).flatMap { line, found in
            found.filter { !String(line[..<$0.range.lowerBound]).matches(untilBefore) }.map(\.date)
        }.max()
        return lines.indices.flatMap { index in
            dates[index].map { found in
                Mention(date: found.date, place: place(
                    before: String(lines[index][..<found.range.lowerBound]),
                    after: String(lines[index][found.range.upperBound...]),
                    lineAbove: index > 0 ? lines[index - 1] : "", isAtTop: index < topLines,
                    isInColumn: isInColumn(index, found.date),
                    isMuchOlder: newest.map { $0.year - found.date.year > longestDelay } ?? false))
            }
        }
    }

    /// Letterhead and address of the reader have about as many lines.
    private static let topLines = 10

    /// In years. No letter is so much older than a date that it names, apart from a deadline.
    private static let longestDelay = 3

    private static func place(
        before: String, after: String, lineAbove: String, isAtTop: Bool, isInColumn: Bool, isMuchOlder: Bool
    ) -> Mention.Place {
        let endsLine = isBlank(after)
        if before.matches(issueLabel) { return .marked }
        // `Musterstadt, Donnerstag, 12.03.2026` is a date of issue. Without a town, it is an appointment.
        if let weekday = before.range(of: weekdayBefore, options: .regularExpression) {
            let before = String(before[..<weekday.lowerBound])
            if before.matches(issueLabel) { return .marked }
            let isAfterTown = before.contains(",") && before.matches(placeBefore) && !before.matches(otherLabel)
            return endsLine && isAfterTown ? .marked : .markedAsAnother
        }
        if before.matches(otherLabel) { return .markedAsAnother }
        if endsLine, before.matches(placeBefore) {
            // `Max Mustermann, 05.11.1984` looks the same, but is a date of birth.
            return isMuchOlder && before.matches(nameBefore) ? .markedAsAnother : .marked
        }
        if before.matches(titleBefore) { return .top }

        guard isBlank(before) else { return .sentence }
        let hasIssueLabel = lineAbove.matches(issueLabel)
        if !hasIssueLabel, lineAbove.matches(otherLabel) { return .markedAsAnother }
        if isInColumn || lineAbove.matches(openSentence) { return .sentence }
        // Further down, `Datum` alone is the title of a column.
        if endsLine, hasIssueLabel, isAtTop || !lineAbove.matches("^\\h*(?:datum|date)\\h*$") { return .marked }
        if endsLine { return isAtTop ? .top : .alone }
        return after.matches("^,?\\h{1,3}[0-9]{1,2}:[0-9]{2}") ? .alone : .sentence
    }

    private static func isBlank(_ text: some StringProtocol) -> Bool { !text.contains { $0.isLetter || $0.isNumber } }

    // All in the form of `foldedForComparison`, and for what stands before the date.

    private static let issueLabel = """
        (?:(?:^|[^\\p{L}])(?:(?:rechnungs|ausstellungs|beleg|bescheid|brief|erstell(?:ungs)?|auszugs|druck\
        |angebots|abrechnungs|berichts|befund|mahn|tages)-?)?datum\
        |rechnungs(?:-|datum)?\\h?(?:=|/|und|gleich)\\h?(?:liefer|leistungs)-?datum\
        |(?:^|[^\\p{L}])(?:erstellt|ausgestellt|ausgefertigt|gedruckt)\\ham\
        |(?:^|[^\\p{L}\\h]\\h{0,3})(?:(?:invoice|issue|letter|statement|receipt)\\h)?date(?:\\hof\\hissue)?\
        |(?:^|[^\\p{L}])issued(?:\\hon)?)\
        \\h{0,2}[:.]?\\h{0,3}$
        """

    /// Labels that never belong to the date of issue.
    private static let otherLabel = """
        (?:(?:^|[^\\p{L}])(?:geb\\.?|geboren|fallig|zahlbar|spatestens|eingegangen|gultig|lieferung|leistung|due|until|born|expires)\
        (?:\\h(?:am|ab|bis|zum|on|by)){0,2}\
        |(?:^|[^\\p{L}])bis(?:\\hzum)?\
        |\\p{L}{3}datum|(?:due|delivery|order|service|payment|start|end|birth|expiry)\\hdate|date\\hof\\hbirth\
        |(?:termin|frist|beginn|zeitraum)(?:\\ham)?\
        |termin\\h(?:in|im|bei|beim|mit)\\h[^0-9]*\
        |\\p{L}{2,}tag|samstag|sonnabend|\\p{L}{3,}day)\
        \\h{0,2}[:.,]?\\h{0,3}$
        """

    private static let weekdayBefore = """
        (?<!\\p{L})(?:(?:mon|diens|donners|frei|sams|sonn)tag|mittwoch|sonnabend|(?:mon|tues|wednes|thurs|fri|satur|sun)day\
        |(?:mo|di|mi|do|fr|sa|so|mon|tue|wed|thu|fri|sat|sun)(?=[.,]))[.,]{0,2}\\h{0,2}(?:den\\h{1,2})?$
        """

    private static let untilBefore = "(?:^|[^\\p{L}])(?:bis|until)(?:\\hzum)?\\h{0,3}$"

    private static let nameBefore = "^\\h*\\p{L}[\\p{L}.-]*(?:\\h[\\p{L}.-]+){1,3}\\h?,\\h*$"

    /// A town, perhaps with its postal code. Not `Termin in Musterstadt`.
    private static let placeBefore =
        "^\\h*(?:[0-9]{5}\\h)?(?!.*(?<!\\p{L})(?:\\p{L}*termin|in|bis|ab|seit|vom|zum)(?!\\p{L}))(?!(?:herrn?|frau|mr|mrs|ms)\\b)\\p{L}[\\p{L}./()-]*(?:\\h[\\p{L}./()-]+){0,3}(?:\\h?[,.]\\h?(?:den\\h)?|\\hden\\h)\\h*$"

    private static let titleBefore = """
        ^\\h*\\p{L}*(?:rechnung|bescheid|quittung|beleg|bon|gutschrift|bestatigung|invoice|receipt)\
        (?:\\h(?:nr|nummer|no|number)\\b[.:]?)?(?:\\h[\\p{L}0-9./-]*[0-9][\\p{L}0-9./-]*)?(?:\\h(?:vom|of))?[:,]?\\h*$
        """

    /// The line above ends in the middle of a sentence, as in `Satzung vom`.
    private static let openSentence = "(?:^|\\h)(?:vom|am|zum|ab|seit|von|und|der|on|from|since|by|of)\\h*$"
}
