/// Finds out whether a document could be about another year than the chosen one.
public enum TaxYear {
    /// Whether the user should look at the year.
    ///
    /// If the text names years in words such as `Steuerjahr 2025`, `Bescheid für 2025` or `01.01.2025
    /// bis 31.12.2025`, it must be the only one. Otherwise it has to be the year of the date of
    /// issue, and no other date may be from the year before or after it: a receipt from January can
    /// be about December.
    public static func isDoubtful(_ year: Int, dateOfIssue: CalendarDate?, in text: String) -> Bool {
        let folded = text.foldedForComparison
        let named = named(in: folded)
        if !named.isEmpty { return named != [year] }
        guard let dateOfIssue, dateOfIssue.year == year else { return true }
        return folded.split(whereSeparator: \.isNewline)
            .flatMap { DateNotations.all(in: String($0)) }
            .contains { abs($0.date.year - year) == 1 }
    }

    private static func named(in folded: String) -> Set<Int> {
        // On a receipt for a donation, this is when the tax office last looked at the club.
        let text = folded.replacing(/letzten\s{1,3}veranlagungszeitraum\s{1,3}[0-9]{4}/, with: "")
        let afterAWord = text.matches(of: /(?:jahr(?:es)?|zeitraum|\bfur|steuer[a-z]*|bescheid|erklarung|bescheinigung|zahlung(?:en)?|betrag|\byear)[:,]?\s{1,3}(20[0-9]{2}|19[0-9]{2})(?![0-9])(?!\h?[.\/-]\h?[0-9])/)
        let period = text.matches(of: /\b0?1\.\h?(?:0?1\.\h?|januar\h)(?:([0-9]{4})\h{0,2})?(?:bis|-|–)(?:\hzum)?\h{0,2}31\.\h?(?:12\.\h?|dezember\h)([0-9]{4})/)
        return Set(afterAWord.compactMap { Int($0.1) } + period.compactMap { match in
            let end = Int(match.2)
            return match.1 == nil || match.1.flatMap { Int($0) } == end ? end : nil
        })
    }
}
