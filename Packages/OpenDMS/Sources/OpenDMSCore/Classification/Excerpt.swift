import Foundation

/// The part of a document's text that fits into the model's context.
public enum Excerpt {
    private static let reservedTokens = 1400
    private static let cutMarker = "\n[...]\n"

    public static func characterBudget(contextTokens: Int) -> Int {
        min(max((contextTokens - reservedTokens) * 5 / 2, 1500), 12000)
    }

    /// The whole text if it fits. Otherwise three quarters from the start and one
    /// quarter from the end of the last page, never more than `maxCharacters`.
    public static func make(from pages: [PageText], maxCharacters: Int) -> String {
        // Blank pages, such as empty backs of a duplex scan, carry nothing.
        let texts = pages
            .sorted { $0.page < $1.page }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let whole = texts.joined(separator: "\n")
        guard whole.count > maxCharacters, let last = texts.last else { return whole }

        let available = maxCharacters - cutMarker.count
        guard available > 0 else { return String(whole.prefix(max(maxCharacters, 0))) }
        let end = last.suffix(available / 4)
        // A short last page leaves more room for the start.
        return whole.prefix(available - end.count) + cutMarker + end
    }
}
