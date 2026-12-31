/// Compares names of senders, and finds them in recognized text.
///
/// Case, diacritics, punctuation, line breaks and legal forms make no difference. In long
/// words a misread letter is accepted. Every word has to match for itself, because names
/// that differ in one word belong to different senders: `Finanzamt Köln`, `Finanzamt Bonn`.
public enum SenderMatcher {
    /// Shorter names occur in many texts by chance.
    private static let shortestName = 3
    /// One letter makes a different name of a shorter word: `Müller`, `Möller`.
    private static let shortestMisreadWord = 8

    /// Accepts one misread letter in a word of up to 13 letters, and two in most longer ones.
    public static let usualSimilarity = 0.85

    /// Whether the text contains the name as whole words.
    ///
    /// - Parameter similarity: How alike two long words must be to count as the same, from 0 to 1.
    public static func occurs(_ sender: String, in text: String, similarity: Double = usualSimilarity) -> Bool {
        let name = withoutLegalForms(words(in: sender))
        let letters = name.joined()
        guard letters.count >= shortestName, letters.contains(where: \.isLetter) else { return false }
        let text = words(in: text)
        // The text as it is, too, because `AG` can also mean a court: `Schreiben vom AG Bonn`.
        return [text, withoutLegalForms(text)].contains { text in
            text.indices.contains { matches(name, letters, text[$0...], similarity) }
        }
    }

    /// Whether both names mean the same sender.
    public static func same(_ a: String, _ b: String) -> Bool {
        let a = withoutLegalForms(words(in: a)), b = withoutLegalForms(words(in: b))
        if a.isEmpty || b.isEmpty { return false }
        return a.joined() == b.joined() || a.count == b.count && zip(a, b).allSatisfy { alike($0, $1, usualSimilarity) }
    }

    /// The words of the name in lower case, without diacritics, punctuation and legal forms.
    public static func normalize(_ sender: String) -> String {
        withoutLegalForms(words(in: sender)).joined(separator: " ")
    }

    // MARK: Words

    private static func words(in text: String) -> [String] {
        text.foldedForComparison.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static let legalForms = [
        ["co", "kg"], ["gmbh"], ["ag"], ["kg"], ["eg"], ["e", "g"], ["e", "v"], ["a", "g"], ["mbh"], ["ug"], ["se"],
    ]

    /// The first word always stays: `AG Musterstadt` is a court, and without `AG` only the town
    /// would be left. `ev` stays as well, because it also means a church.
    private static func withoutLegalForms(_ words: [String]) -> [String] {
        var result: [String] = []
        var rest = words[...]
        while let word = rest.first {
            if !result.isEmpty, let form = legalForms.first(where: { rest.starts(with: $0) }) {
                rest = rest.dropFirst(form.count)
            } else {
                result.append(word)
                rest = rest.dropFirst()
            }
        }
        return result
    }

    // MARK: Matching

    /// Whether the text starts with the name.
    private static func matches(_ name: [String], _ letters: String, _ text: ArraySlice<String>, _ similarity: Double) -> Bool {
        if text.count >= name.count, zip(name, text).allSatisfy({ alike($0, $1, similarity) }) { return true }
        // Divided differently, for example by a hyphen at the end of a line.
        guard letters.count >= shortestMisreadWord else { return false }
        var rest = letters[...]
        for word in text {
            guard rest.hasPrefix(word) else { return false }
            rest = rest.dropFirst(word.count)
            if rest.isEmpty { return true }
        }
        return false
    }

    /// Whether both are the same word, one of them possibly misread. Digits must be equal.
    private static func alike(_ a: String, _ b: String, _ similarity: Double) -> Bool {
        if a == b { return true }
        let length = max(a.count, b.count)
        guard min(a.count, b.count) >= shortestMisreadWord, a.filter(\.isNumber) == b.filter(\.isNumber),
              Double(abs(a.count - b.count)) <= (1 - similarity) * Double(length)
        else { return false }
        return 1 - Double(editDistance(Array(a), Array(b))) / Double(length) >= similarity
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (row, character) in a.enumerated() {
            var current = [row + 1]
            for column in b.indices {
                current.append(min(
                    previous[column] + (character == b[column] ? 0 : 1), previous[column + 1] + 1, current[column] + 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
