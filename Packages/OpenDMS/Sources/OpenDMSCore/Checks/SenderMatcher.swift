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

        return Spelling.tolerant.contains { spelling in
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
        Spelling.tolerant.contains { spelling in
            let a = withoutLegalForms(words(in: a, spelling), isName: true)
            let b = withoutLegalForms(words(in: b, spelling), isName: true)
            // Two names are not compared by chance, so `T-Mobile` and `TMobile` may be short.
            return !a.isEmpty && !b.isEmpty
                && (alike(a, b[...], usualSimilarity) || dividedDifferently(a, b[...], atLeast: 1) == b.count)
        }
    }

    /// The words of the name in lower case, without diacritics, punctuation and legal forms.
    public static func normalize(_ sender: String) -> String {
        withoutLegalForms(words(in: sender, .plain), isName: true).map(\.text).joined(separator: " ")
    }

    /// The same for two names only if they certainly mean the same sender, so that a document can be
    /// filed without the user. `nil` if the name says nothing.
    ///
    /// Unlike `same`, accepts no misreading and no lost umlaut. Only case, spaces, punctuation, legal
    /// forms, and `ß` or umlauts written as two letters make no difference.
    public static func filingKey(_ sender: String) -> String? {
        let letters = letters(of: sender)
        guard letters.count > 1, !legalForms.contains(where: { $0.joined() == letters }) else { return nil }
        // `R+V` is not `R V`. Ligatures become the letters that they stand for.
        let sender = sender.precomposedStringWithCompatibilityMapping.replacing("+", with: " plus ")
        let key = withoutLegalForms(words(in: sender, .certain), isName: true).map(\.text).joined(separator: " ")
        return key.contains(where: \.isLetter) ? key : nil
    }

    // MARK: Words

    /// `Müller` can be written as `Muller`, if the dots were lost, or as `Mueller`. These two are
    /// not compared with each other, because `Bauer` and `Baur` are different names.
    ///
    /// `certain` is `transcribed` with all other accents.
    private enum Spelling {
        case plain, transcribed, certain
        static let tolerant = [plain, transcribed]
    }

    private struct Word {
        let text: String
        private let originalCount: Int
        /// Whether it contains an umlaut that is written as two letters here.
        let isTranscribed: Bool
        /// Whether it is written in capitals.
        let isCapital: Bool
        let isAbbreviation: Bool

        init(_ original: String, _ spelling: Spelling) {
            let text = SenderMatcher.fold(original, spelling)
            self.text = text
            originalCount = original.count
            isTranscribed = spelling == .transcribed && !original.isASCII && text != original.foldedForComparison
            isCapital = original.contains(where: \.isLetter) && !original.contains(where: \.isLowercase)
            isAbbreviation = isCapital && originalCount <= longestAbbreviation && text != and
        }

        // Not stored, because a long text has many words and few of them get this far.
        var letters: [Character] { Array(text) }
        var digits: String { text.filter(\.isNumber) }

        /// Whether one wrong letter still leaves the same name. Umlauts count as one letter, also
        /// in `Schaefer`, and so does `ß`.
        var isLong: Bool {
            originalCount >= shortestLongWord && text.replacing(/[aou]e/, with: "a").count >= shortestLongWord
        }
    }

    private static let and = "und"

    private static func words(in text: String, _ spelling: Spelling) -> [Word] {
        text.withoutInvisibleCharacters.replacing("&", with: " \(and) ")
            .split { !$0.isLetter && !$0.isNumber }
            .map { Word(String($0), spelling) }
    }

    private static func fold(_ word: String, _ spelling: Spelling) -> String {
        if word.isASCII { return word.lowercased() }
        if spelling == .plain { return word.foldedForComparison }
        let transcribed = word.precomposedStringWithCanonicalMapping.lowercased()
            .replacing("ä", with: "ae").replacing("ö", with: "oe").replacing("ü", with: "ue")
        return spelling == .certain ? transcribed.replacing("ß", with: "ss") : transcribed.foldedForComparison
    }

    private static let legalForms = [
        [and, "co", "kg"], [and, "co", "ohg"], [and, "co", "kgaa"], ["co", "kg"], ["gmbh"], ["ggmbh"], ["mbh"], ["ug"], ["ag"],
        ["aktiengesellschaft"], ["se"], ["kg"], ["kgaa"], ["ohg"], ["eg"], ["e", "g"], ["e", "v"], ["e", "k"], ["a", "g"],
    ]

    /// The first word always stays: `AG Musterstadt` is a court, and without `AG` only the town
    /// would be left. `ev` stays as well, because it also means a church. Single letters are only
    /// a legal form if they start with a small one, as in `e.K.`, or at the end of a name.
    /// Otherwise they are initials, as in `Dr. E. K. Muster`.
    private static func withoutLegalForms(_ words: [Word], isName: Bool) -> [Word] {
        var result: [Word] = []
        var rest = words[...]
        while let word = rest.first {
            let form = result.isEmpty ? nil : legalForms.first { form in
                rest.count >= form.count && zip(rest, form).allSatisfy { $0.text == $1 }
                    && (form[0].count > 1 || !word.isCapital || isName && rest.count == form.count)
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
        let parts = sender.withoutInvisibleCharacters.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).map(String.init)
        // What comes after the last letter of the name is a legal form.
        guard all.count > 1, let end = parts.indices.first(where: { letters(of: parts[...$0].joined(separator: " ")) == all })
        else { return false }
        let name = parts[...end].joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
        guard !name.contains(where: \.isLowercase), name.contains(where: { $0.isLetter || $0 == "&" || $0 == "+" })
        else { return false }
        let pattern = NSRegularExpression.escapedPattern(for: name).replacing(" ", with: "\\s+")
        return text.withoutInvisibleCharacters.precomposedStringWithCanonicalMapping
            .matches("(?<![\\p{L}\\p{N}_&+])\(pattern)(?![\\p{L}\\p{N}_&+])")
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
            } else if abs(a.text.utf8.count - b.text.utf8.count) > 3 {
                // Longer than one letter can be.
                return false
            } else if a.isTranscribed || b.isTranscribed {
                // One wrong letter would turn `Schäfers` into `Schiefers`.
                return false
            } else if !a.digits.isEmpty, !b.digits.isEmpty, a.digits != b.digits {
                return false
            } else {
                let (restOfA, restOfB) = difference(a, b)
                // Most words end here. `rn` for `m` leaves three letters.
                guard restOfA.count + restOfB.count <= 3 else { return false }
                let isLong = a.isLong && b.isLong
                if lookAlike(restOfA, restOfB) {
                    if !isLong { needsProof = true }
                } else if !isLong || !isOneLetter(restOfA, restOfB, a, b, similarity) {
                    return false
                }
            }
        }
        return hasProof || !needsProof
    }

    /// What is left of both words without the same start and the same end.
    private static func difference(_ a: Word, _ b: Word) -> (ArraySlice<Character>, ArraySlice<Character>) {
        let start = zip(a.letters, b.letters).prefix { $0 == $1 }.count
        let a = a.letters[start...], b = b.letters[start...]
        let end = zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
        return (a.dropLast(end), b.dropLast(end))
    }

    /// Whether scans often confuse the two. Only once in a word: `Köin` is `Köln`.
    private static func lookAlike(_ a: ArraySlice<Character>, _ b: ArraySlice<Character>) -> Bool {
        let pair: Set = [String(a), String(b)]
        return [["l", "i", "1"], ["o", "0"], ["rn", "m"]].contains { pair.isSubset(of: $0) }
    }

    private static func isOneLetter(
        _ restOfA: ArraySlice<Character>, _ restOfB: ArraySlice<Character>, _ a: Word, _ b: Word, _ similarity: Double
    ) -> Bool {
        guard restOfA.count <= 1, restOfB.count <= 1 else { return false }
        // A digit can be a misread letter, but an additional one is part of the name.
        if restOfA.count != restOfB.count, a.digits != b.digits { return false }
        return 1 - 1 / Double(max(a.letters.count, b.letters.count)) >= similarity
    }

    /// How many words of the text are the name, if it is only divided differently, for example by
    /// a hyphen at the end of a line.
    private static func dividedDifferently(
        _ name: [Word], _ text: ArraySlice<Word>, atLeast minimum: Int = shortestLongWord
    ) -> Int? {
        guard let first = name.first, let start = text.first,
              first.text.hasPrefix(start.text) || start.text.hasPrefix(first.text)
        else { return nil }
        let letters = name.map(\.text).joined()
        guard letters.count >= minimum else { return nil }
        var rest = letters[...]
        for (index, word) in text.enumerated() {
            guard rest.hasPrefix(word.text) else { return nil }
            rest = rest.dropFirst(word.text.count)
            if rest.isEmpty { return index + 1 }
        }
        return nil
    }
}
