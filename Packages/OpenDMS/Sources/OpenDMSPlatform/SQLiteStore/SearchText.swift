import Foundation
import GRDB

/// How text gets into the search index, and how a query has to look to find it there.
///
/// After a change, a new migration has to build the index again. Migration 3 uses these rules as they
/// are now, so if the index gets another column, only the newest migration may fill it.
enum SearchText {
    // MARK: Rules

    /// Text as it is in the index, still good to read. Without soft hyphens and ligatures, which
    /// hide words, and with `ss` for `ß`, because FTS5 has no rule for it. The combining mark after `ss`
    /// makes no difference for FTS5. It shows where an excerpt has to get its `ß` back.
    static func prepared(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text }
        var text = text.precomposedStringWithCanonicalMapping
        if text.unicodeScalars.contains("\u{AD}") {
            text = text.replacingOccurrences(of: "\u{AD}\\h*\\R\\h*(?=\\p{Ll})", with: "", options: .regularExpression)
                .replacing("\u{AD}", with: "")
        }
        for (ligature, letters) in ligatures where text.unicodeScalars.contains(ligature) {
            text = text.replacingOccurrences(of: String(ligature), with: letters)
        }
        return text.replacing("ß", with: "ss\u{331}").replacing("ẞ", with: "SS\u{331}")
    }

    private static let ligatures: [(Unicode.Scalar, String)] = [
        ("\u{FB00}", "ff"), ("\u{FB01}", "fi"), ("\u{FB02}", "fl"), ("\u{FB03}", "ffi"), ("\u{FB04}", "ffl"),
        ("\u{FB05}", "st"), ("\u{FB06}", "st"),
    ]

    /// Other ways to write something in the text, which are in the index as well.
    ///
    /// - Parameter text: From `prepared`.
    static func otherForms(in text: String) -> [(form: String, range: Range<String.Index>)] {
        rules.flatMap { rule in text.matches(rule.pattern).map { (rule.form(String(text[$0])), $0) } }
    }

    private static let rules: [(pattern: NSRegularExpression, form: @Sendable (String) -> String)] = [
        // A word that is divided at the end of a line. It can also have a hyphen of its own, as in
        // `E-Mail`, so both ways count.
        (.fixed(startOfWord + "[\\p{L}\\p{M}]++[-\u{2010}¬]\\h*\\R\\h*\\p{Ll}[\\p{L}\\p{M}]*"), { $0.filter(\.isLetter) }),
        (iban, { $0.filter { !$0.isWhitespace } }),
        (amount, { $0.replacing(".", with: "") }),
        (.fixed(startOfWord + "[\\p{L}\\p{M}]*[äöüÄÖÜ][\\p{L}\\p{M}]*"), {
            $0.lowercased().replacing("ä", with: "ae").replacing("ö", with: "oe").replacing("ü", with: "ue")
        }),
    ]

    /// Without it, the time would grow with the square of the length of a word.
    private static let startOfWord = "(?<![\\p{L}\\p{M}])"
    /// In groups of four. Small letters only if the rest has digits, because words can look the same.
    private static let iban = NSRegularExpression.fixed(
        "(?<![\\p{L}\\p{N}])(?:[A-Z]{2}[0-9]{2}(?:\\h?[A-Z0-9]{4}){2,7}(?:\\h?[A-Z0-9]{1,3})?"
        + "|[A-Za-z]{2}[0-9]{2}(?:\\h?[0-9]{4}){2,7}(?:\\h?[0-9]{1,3})?)(?![\\p{L}\\p{N}])")
    /// With dots between the thousands.
    private static let amount = NSRegularExpression.fixed(
        "(?<![0-9.,])[0-9]{1,3}(?:\\.[0-9]{3})+(?:,[0-9]{1,2})?(?![0-9])(?!\\.[0-9])")

    /// The words of each part of a query, all different. A document has to contain every part, and its
    /// last word can be longer. `T-Mobile` is one part.
    static func parts(of query: String, _ words: WordFinder) throws -> [[String]] {
        // Nobody types more, and every word takes time.
        var wordsLeft = 20
        var text = prepared(String(query.unicodeScalars.prefix(1_000)))
        for pattern in [iban, amount] {
            for range in text.matches(pattern).reversed() {
                text.replaceSubrange(range, with: text[range].filter { !$0.isWhitespace && $0 != "." })
            }
        }
        var parts: [[String]] = []
        for part in text.split(whereSeparator: \.isWhitespace) where wordsLeft > 0 {
            let words = Array(try words.words(in: String(part)).prefix(wordsLeft))
            if words.isEmpty || parts.contains(words) { continue }
            parts.append(words)
            wordsLeft -= words.count
        }
        return parts
    }

    // MARK: Excerpts

    private static let charactersBefore = 30, charactersInAll = 150
    /// In bytes, so that the words found together fit into the excerpt.
    private static let bytesTogether = 110

    /// The place where most parts of the query are, in the first column that has it.
    ///
    /// Not with `snippet` of FTS5, because its time grows with the square of the number of matches.
    ///
    /// - Parameter columns: From the index.
    static func excerpt(from columns: [String], parts: [[String]], _ words: WordFinder) throws -> AttributedString {
        var best = (column: 0, start: 0, count: 0)
        for (index, column) in columns.enumerated() where best.count < parts.count {
            try Task.checkCancellation()
            var last = [Int?](repeating: nil, count: parts.count)
            words.find(parts, in: column) { part, range in
                last[part] = range.lowerBound
                let together = last.compactMap { $0 }.filter { $0 > range.upperBound - bytesTogether }
                if together.count > best.count { best = (index, together.min() ?? range.lowerBound, together.count) }
                return best.count < parts.count
            }
        }
        if best.count == 0 {
            search: for (index, column) in columns.enumerated() {
                for (form, range) in otherForms(in: column) where words.contains(parts, in: form) {
                    best = (index, column.utf8.distance(from: column.startIndex, to: range.lowerBound), 1)
                    break search
                }
            }
        }
        return excerpt(from: columns[best.column], around: best.start, parts: parts, words)
    }

    private static func excerpt(
        from text: String, around offset: Int, parts: [[String]], _ words: WordFinder
    ) -> AttributedString {
        let scalars = text.unicodeScalars, found = text.utf8.index(text.startIndex, offsetBy: offset)
        var start = scalars.index(found, offsetBy: -charactersBefore, limitedBy: scalars.startIndex) ?? scalars.startIndex
        // Not in the middle of a word.
        if start > scalars.startIndex {
            start = scalars[start..<found].firstIndex { $0.properties.isWhitespace }.map(scalars.index(after:)) ?? found
        }
        var end = scalars.index(start, offsetBy: charactersInAll, limitedBy: scalars.endIndex) ?? scalars.endIndex
        if end < scalars.endIndex {
            end = scalars[found..<end].lastIndex { $0.properties.isWhitespace } ?? end
        }

        let part = String(scalars[start..<end])
        var ranges: [Range<String.Index>] = []
        words.find(parts, in: part) { _, range in
            ranges.append(part.utf8.index(part.startIndex, offsetBy: range.lowerBound)
                ..< part.utf8.index(part.startIndex, offsetBy: range.upperBound))
            return true
        }
        for (form, range) in otherForms(in: part) where words.contains(parts, in: form) { ranges.append(range) }

        var excerpt = AttributedString(start > scalars.startIndex ? "…" : ""), position = part.startIndex
        for range in ranges.sorted(by: { ($0.lowerBound, $1.upperBound) < ($1.lowerBound, $0.upperBound) })
        where range.lowerBound >= position {
            excerpt += AttributedString(readable(part.unicodeScalars[position..<range.lowerBound]))
            var run = AttributedString(readable(part.unicodeScalars[range]))
            run.inlinePresentationIntent = .stronglyEmphasized
            excerpt += run
            position = range.upperBound
        }
        excerpt += AttributedString(readable(part.unicodeScalars[position...]))
        if end < scalars.endIndex { excerpt += AttributedString("…") }
        return excerpt
    }

    /// On one line, and with `ß` again.
    private static func readable(_ text: Substring.UnicodeScalarView) -> String {
        String(text).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacing("ss\u{331}", with: "ß").replacing("SS\u{331}", with: "ẞ")
    }
}

/// Divides text into words exactly as the index does: in lower case and without diacritics.
struct WordFinder {
    private let tokenizer: any FTS5Tokenizer

    init(_ db: Database) throws { tokenizer = try db.makeTokenizer(.unicode61(diacritics: .remove)) }

    func words(in text: String) throws -> [String] { try tokenizer.tokenize(document: text).map(\.token) }

    /// Whether one of the parts is at the beginning of the text.
    func contains(_ parts: [[String]], in text: String) -> Bool {
        var isFound = false
        find(parts, in: text) { _, range in
            isFound = range.lowerBound == 0
            return !isFound
        }
        return isFound
    }

    /// Calls `found` with the number of a part and its place in UTF-8, until that returns `false`.
    /// Takes as long as the text is long, however often a part occurs.
    func find(_ parts: [[String]], in text: String, _ found: (Int, Range<Int>) -> Bool) {
        withoutActuallyEscaping(found) { found in
            let search = Search(parts: parts.map { $0.map { Array($0.utf8) } }, found: found)
            var text = text
            text.withUTF8 { bytes in
                bytes.withMemoryRebound(to: CChar.self) { characters in
                    _ = tokenizer.tokenize(
                        context: Unmanaged.passUnretained(search).toOpaque(), tokenization: .document,
                        pText: characters.baseAddress, nText: CInt(clamping: characters.count)
                    ) { context, _, token, count, start, end in
                        guard let context, let token else { return 1 }
                        let word = UnsafeRawBufferPointer(start: token, count: Int(count))
                        return Unmanaged<Search>.fromOpaque(context).takeUnretainedValue()
                            .goOn(word, Int(start)..<Int(end)) ? 0 : 1
                    }
                }
            }
        }
    }

    private final class Search {
        private let parts: [[[UInt8]]]
        private let found: (Int, Range<Int>) -> Bool
        /// How many words of each part were the last ones, and where they started.
        private var progress: [(count: Int, start: Int)]

        init(parts: [[[UInt8]]], found: @escaping (Int, Range<Int>) -> Bool) {
            self.parts = parts
            self.found = found
            progress = parts.map { _ in (0, 0) }
        }

        func goOn(_ word: UnsafeRawBufferPointer, _ range: Range<Int>) -> Bool {
            for (index, part) in parts.enumerated() {
                func matches(_ count: Int) -> Bool {
                    count == part.count - 1 ? word.starts(with: part[count]) : word.elementsEqual(part[count])
                }
                if !matches(progress[index].count) {
                    progress[index].count = 0
                    if !matches(0) { continue }
                }
                if progress[index].count == 0 { progress[index].start = range.lowerBound }
                progress[index].count += 1
                guard progress[index].count == part.count else { continue }
                progress[index].count = 0
                if !found(index, progress[index].start..<range.upperBound) { return false }
            }
            return true
        }
    }
}

private extension NSRegularExpression {
    /// Only for patterns in the code. Keep the result, because making it takes longer than using it.
    static func fixed(_ pattern: String) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern) } catch { preconditionFailure("Wrong pattern") }
    }
}

private extension String {
    func matches(_ expression: NSRegularExpression) -> [Range<String.Index>] {
        expression.matches(in: self, range: NSRange(location: 0, length: utf16.count)).compactMap { Range($0.range, in: self) }
    }
}
