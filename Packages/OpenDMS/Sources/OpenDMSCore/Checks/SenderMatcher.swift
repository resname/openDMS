import Foundation

/// Compares names of senders, and finds them in recognized text.
///
/// Case, umlauts, punctuation, line breaks and legal forms make no difference, and typical
/// misreadings are accepted. Every word has to match for itself, because names that differ in
/// one word belong to different senders: `Finanzamt Köln`, `Finanzamt Bonn`.
public enum SenderMatcher {
    /// Words of up to three letters are often abbreviations. In capitals they are different words:
    /// `ING` is a bank, `Ing.` an engineer.
    private static let longestAbbreviation = 3
    /// One letter makes a different name of a shorter word: `Müller`, `Möller`.
    private static let shortestLongWord = 8

    /// Accepts one wrong letter in every long word.
    public static let usualSimilarity = 0.85

    /// Whether the text contains the name as whole words.
    ///
    /// - Parameter similarity: How alike two long words must be to count as the same, from 0 to 1.
    ///   More than one wrong letter is never accepted.
    public static func occurs(_ sender: String, in text: String, similarity: Double = usualSimilarity) -> Bool {
        let letters = letters(of: sender), isOneWord = normalize(sender) == letters
        if legalForms.contains(where: { $0.joined() == letters }) { return false }
        if letters.count < longestAbbreviation || isOneWord && letters.count == longestAbbreviation {
            return occursAsWritten(sender, in: text)
        }
        guard letters.contains(where: \.isLetter) else { return false }

        return Spelling.allCases.contains { spelling in
            let name = withoutLegalForms(words(in: sender, spelling), isName: true)
            let text = words(in: text, spelling)
            // The text as it is, too, because `AG` can also mean a court: `Schreiben vom AG Bonn`.
            return [text, withoutLegalForms(text, isName: false)].contains { text in
                text.indices.contains { startsWith(name, text[$0...], similarity) }
            }
        }
    }

    /// Whether both names mean the same sender.
    public static func same(_ a: String, _ b: String) -> Bool {
        Spelling.allCases.contains { spelling in
            let a = withoutLegalForms(words(in: a, spelling), isName: true)
            let b = withoutLegalForms(words(in: b, spelling), isName: true)
            return !a.isEmpty && !b.isEmpty && (alike(a, b[...], usualSimilarity) || dividedDifferently(a, b[...]) == b.count)
        }
    }

    /// The words of the name in lower case, without diacritics, punctuation and legal forms.
    public static func normalize(_ sender: String) -> String {
        withoutLegalForms(words(in: sender, .plain), isName: true).map(\.text).joined(separator: " ")
    }

    // MARK: Words

    /// `Müller` can be written as `Muller`, if the dots were lost, or as `Mueller`. These two are
    /// not compared with each other, because `Bauer` and `Baur` are different names.
    private enum Spelling: CaseIterable { case plain, transcribed }

    private struct Word {
        let text: String
        /// The same for letters and digits that are easily confused in a scan.
        let lookalike: String
        let digits: String
        /// Whether it is written in capitals.
        let isCapital: Bool
        let isAbbreviation: Bool

        init(_ original: String, _ spelling: Spelling) {
            let text = SenderMatcher.fold(original, spelling)
            self.text = text
            isCapital = original.contains(where: \.isLetter) && !original.contains(where: \.isLowercase)
            isAbbreviation = isCapital && original.count <= longestAbbreviation && text != and
            lookalike = String(text.replacing("rn", with: "m").map { character in
                switch character {
                case "i", "1": "l"
                case "0": "o"
                default: character
                }
            })
            digits = text.filter(\.isNumber)
        }
    }

    private static let and = "und"

    private static func words(in text: String, _ spelling: Spelling) -> [Word] {
        text.withoutInvisibleCharacters.replacing("&", with: " \(and) ")
            .split { !$0.isLetter && !$0.isNumber }
            .map { Word(String($0), spelling) }
    }

    private static func fold(_ word: String, _ spelling: Spelling) -> String {
        if word.utf8.allSatisfy({ $0 < 128 }) { return word.lowercased() }
        guard spelling == .transcribed else { return word.foldedForComparison }
        return word.precomposedStringWithCanonicalMapping.lowercased()
            .replacing("ä", with: "ae").replacing("ö", with: "oe").replacing("ü", with: "ue")
            .foldedForComparison
    }

    private static let legalForms = [
        [and, "co", "kg"], [and, "co", "ohg"], [and, "co", "kgaa"], ["co", "kg"], ["gmbh"], ["ggmbh"], ["mbh"], ["ug"], ["ag"],
        ["aktiengesellschaft"], ["se"], ["kg"], ["kgaa"], ["ohg"], ["eg"], ["e", "g"], ["e", "v"], ["e", "k"], ["a", "g"],
    ]

    /// The first word always stays: `AG Musterstadt` is a court, and without `AG` only the town
    /// would be left. `ev` stays as well, because it also means a church. In a name, single
    /// letters are only a legal form at the end, because of people such as `Dr. E. K. Muster`.
    private static func withoutLegalForms(_ words: [Word], isName: Bool) -> [Word] {
        var result: [Word] = []
        var rest = words[...]
        while let word = rest.first {
            let form = result.isEmpty ? nil : legalForms.first { form in
                rest.count >= form.count && zip(rest, form).allSatisfy { $0.text == $1 }
                    && (!isName || form[0].count > 1 || rest.count == form.count)
            }
            if let form {
                rest = rest.dropFirst(form.count)
            } else {
                result.append(word)
                rest = rest.dropFirst()
            }
        }
        return result
    }

    /// Without legal forms and `und`, because `1&1` is as short as `11`.
    private static func letters(of name: String) -> String {
        withoutLegalForms(words(in: name, .plain), isName: true).map(\.text).filter { $0 != and }.joined()
    }

    // MARK: Matching

    /// For names such as `ING`, `O2` and `H&M`. Only in capitals, because `An` and `dm` cannot be
    /// told from everyday words.
    private static func occursAsWritten(_ sender: String, in text: String) -> Bool {
        let all = letters(of: sender)
        let parts = sender.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).map(String.init)
        // What comes after the last letter of the name is a legal form.
        guard all.count > 1, let end = parts.indices.first(where: { letters(of: parts[...$0].joined(separator: " ")) == all })
        else { return false }
        let name = parts[...end].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
        guard !name.contains(where: \.isLowercase), name.contains(where: { $0.isLetter || $0 == "&" || $0 == "+" })
        else { return false }
        let pattern = NSRegularExpression.escapedPattern(for: name).replacing(" ", with: "\\s+")
        return text.precomposedStringWithCanonicalMapping.matches("(?<![\\p{L}\\p{N}_&+])\(pattern)(?![\\p{L}\\p{N}_&+])")
    }

    private static func startsWith(_ name: [Word], _ text: ArraySlice<Word>, _ similarity: Double) -> Bool {
        let start = text.prefix(name.count)
        if alike(name, start, similarity), zip(name, start).allSatisfy({ $1.isCapital || !$0.isAbbreviation }) { return true }

        guard let count = dividedDifferently(name, text) else { return false }
        let capitals = text.prefix(count).filter(\.isCapital).map(\.text)
        return name.allSatisfy { !$0.isAbbreviation || capitals.contains($0.text) }
    }

    /// Whether every word is the same or was probably misread. A misread short word counts only
    /// next to a longer one that is right, because `Heim` and `Helm` are both names.
    private static func alike(_ name: [Word], _ text: ArraySlice<Word>, _ similarity: Double) -> Bool {
        guard name.count == text.count else { return false }
        var needsProof = false, hasProof = false
        for (a, b) in zip(name, text) {
            if a.text == b.text {
                if a.text.count > 2, a.text != and { hasProof = true }
            } else if !a.digits.isEmpty, !b.digits.isEmpty, a.digits != b.digits {
                return false
            } else {
                let isLong = min(a.text.count, b.text.count) >= shortestLongWord
                if a.lookalike == b.lookalike {
                    if !isLong { needsProof = true }
                } else if !isLong || !differInOneLetter(a, b, similarity) {
                    return false
                }
            }
        }
        return hasProof || !needsProof
    }

    private static func differInOneLetter(_ a: Word, _ b: Word, _ similarity: Double) -> Bool {
        let a = (letters: Array(a.text), digits: a.digits), b = (letters: Array(b.text), digits: b.digits)
        let length = max(a.letters.count, b.letters.count), difference = length - min(a.letters.count, b.letters.count)
        // A digit can be a misread letter, but an additional one is part of the name.
        guard difference <= (a.digits == b.digits ? 1 : 0), 1 - 1 / Double(length) >= similarity else { return false }
        let start = zip(a.letters, b.letters).prefix { $0 == $1 }.count
        let end = zip(a.letters.reversed(), b.letters.reversed()).prefix { $0 == $1 }.count
        return start + end >= length - 1
    }

    /// How many words of the text are the name, if it is only divided differently, for example by
    /// a hyphen at the end of a line.
    private static func dividedDifferently(_ name: [Word], _ text: ArraySlice<Word>) -> Int? {
        guard let first = name.first, let start = text.first,
              first.text.hasPrefix(start.text) || start.text.hasPrefix(first.text)
        else { return nil }
        let letters = name.map(\.text).joined()
        guard letters.count >= shortestLongWord else { return nil }
        var rest = letters[...]
        for (index, word) in text.enumerated() {
            guard rest.hasPrefix(word.text) else { return nil }
            rest = rest.dropFirst(word.text.count)
            if rest.isEmpty { return index + 1 }
        }
        return nil
    }
}
