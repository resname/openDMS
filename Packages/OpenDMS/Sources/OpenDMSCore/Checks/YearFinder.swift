/// Finds a year in recognized text.
///
/// Four digits can also be part of a customer number or an amount. Those do not count.
public enum YearFinder {
    /// Other numbers of digits could be anything.
    static let supportedYears = 1000...9999

    /// Whether the text names the year on its own, in a complete date, with a month (`7/2026`) or
    /// quarter (`Q1/2026`), or next to the year before or after it (`2025/26`).
    public static func occurs(_ year: Int, in text: String) -> Bool {
        guard supportedYears.contains(year) else { return false }
        let text = text.foldedForComparison
        if DateNotations.occursInADate(year: year, in: text) { return true }

        let next = "(?:\(year + 1)|\(String(year + 1).suffix(2)))"
        let pattern = "(?:(?:0?[1-9]|1[0-2])[/.]|q[1-4][/\\h]|\(year - 1)[/-])?\(year)(?:[/-]\(next))?"
        return text.matches("\(before(year))\(pattern)\(after(year))")
    }

    /// For what follows a label such as `Kundennummer:`, also on the line before.
    static let notAfterALabel =
        "(?<!(?:nr|nummer|number|\\bno|\\baz|zeichen|konto|postfach|\\btel|telefon|fax|\\bid)[.:]{0,2}\\s{0,3})"

    /// Not in a longer word or number, not after a label or a currency, and not
    /// after another number, except for the year before.
    private static func before(_ year: Int) -> String {
        """
        (?<![\\p{L}\\p{N}_#€$])(?<![\\p{L}\\p{N}][/.,+-])\
        \(notAfterALabel)\
        (?<!(?:€|\\beur|\\beuro)\\h{1,2})\
        (?:(?<![0-9]\\h{1,2})|(?<=(?<![\\p{L}\\p{N}/.,-])\(year - 1)\\h{1,2}))
        """
    }

    /// The same for what follows. An amount or a duration may follow, as in `Grundsteuer 2025 201,15`
    /// or `Abrechnung 2025 12 Monate`.
    static func after(_ year: Int) -> String {
        """
        (?![\\p{L}\\p{N}_])(?![/.,:+-][\\p{L}\\p{N}])\
        (?!\\h{0,2}(?:[€$%]|(?:eur|euro|kwh|km|kg|qm|stk|stuck|liter)\\b))\
        (?:(?!\\h{1,2}[0-9]++(?![.,:][0-9]))\
        |(?=\\h{1,2}[0-9]+\\h{0,2}(?:€|(?:eur|euro|tagen?|wochen?|monaten?|monate?|jahren?|jahre?)\\b))\
        |(?=\\h{1,2}\(year + 1)(?![\\p{L}\\p{N}])))
        """
    }
}
