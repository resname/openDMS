import Foundation

/// Builds and reads names of the form `YYYY-MM-DD Sender – Title.ext`.
///
/// A name is always a single path component that is safe to use, whatever the model
/// answered. It has at most 120 characters and, in decomposed Unicode, at most 255 bytes:
/// file URLs decompose names, and file systems limit their length. All names are composed.
public enum FileNamer {
    private static let limit = Length(characters: 120, bytes: 255)
    private static let separator = " – "

    /// Missing parts are left out, and so is the file's own extension at the end of the title.
    /// Without any part, the original name stays, except for what would make it unsafe or too
    /// long.
    public static func name(for metadata: DocumentMetadata, originalName: String) -> String {
        let fileExtension = split(originalName).fileExtension
        let date = metadata.date.map { $0.iso + " " } ?? ""
        var sender = sanitize(metadata.sender ?? "")
        var title = safeTitle(metadata.title, without: fileExtension)

        // A long sender leaves room for the first words of the title.
        var room = limit - Length(fileExtension) - Length(date)
        let shortestTitle = cut(title, to: Length(characters: 20, bytes: 60))
        sender = cut(sender, to: room - Length(separator + shortestTitle))
        if !sender.isEmpty { room = room - Length(sender + separator) }
        title = cut(title, to: room)

        let text = date + [sender, title].filter { !$0.isEmpty }.joined(separator: separator)
        return text.isEmpty ? safeName(from: originalName) : trimmed(text[...]) + fileExtension
    }

    /// Appends ` (2)`, ` (3)` and so on to a valid name, before the extension. The number 1
    /// returns the name unchanged.
    public static func withSuffix(_ name: String, _ number: Int) -> String {
        guard number > 1 else { return name }
        let (base, fileExtension) = split(name.precomposedStringWithCanonicalMapping)
        let ending = " (\(number))" + fileExtension
        return nonEmpty(cut(base, to: limit - Length(ending))) + ending
    }

    /// Reads a name in the form of this app. `nil` without a date at the start.
    ///
    /// Some names can be read in more than one way. These rules decide:
    /// - A number from 2 to 999 in brackets at the end is the suffix of a taken name,
    ///   even if it was part of the title.
    /// - The first ` – ` separates sender and title. If the sender contains one, its rest
    ///   counts as title.
    /// - Without ` – ` the text is the title, and the sender is empty.
    public static func parse(_ name: String) -> (date: CalendarDate, sender: String, title: String)? {
        var base = split(name.precomposedStringWithCanonicalMapping).base[...]
        if let suffix = base.firstMatch(of: /\ \(([2-9]|[1-9][0-9]{1,2})\)$/) {
            base = base[..<suffix.range.lowerBound]
        }
        guard let date = CalendarDate(iso: String(base.prefix(10))) else { return nil }
        let text = base.dropFirst(10)
        guard text.isEmpty || text.hasPrefix(" ") else { return nil }
        guard let dash = text.range(of: separator) else { return (date, "", trimmed(text)) }
        return (date, trimmed(text[..<dash.lowerBound]), trimmed(text[dash.upperBound...]))
    }

    /// Makes text safe as a part of a name. The result can be empty.
    ///
    /// `/` and `:` become `-`. Control characters and white space become single spaces.
    /// Leading dots, which would hide the file, invisible characters and unassigned ones
    /// disappear.
    public static func sanitize(_ part: String) -> String {
        // Scalars, because a slash with a combining mark is one character that is not "/".
        var result = String.UnicodeScalarView()
        var spaceIsDue = false
        for scalar in part.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                spaceIsDue = true
            } else if !mustGo(scalar), !result.isEmpty || canStartAName(scalar) {
                if spaceIsDue, !result.isEmpty { result.append(" ") }
                spaceIsDue = false
                result.append(isPathSeparator(scalar) ? "-" : scalar)
            }
        }
        return String(result).precomposedStringWithCanonicalMapping
    }

    // MARK: Scalars

    /// Finder shows `:` as `/`.
    private static func isPathSeparator(_ scalar: Unicode.Scalar) -> Bool { scalar == "/" || scalar == ":" }

    /// Unassigned scalars, because APFS refuses names that contain one. Invisible ones, for
    /// example soft hyphens, and marks that reverse the direction of text. The two joiners
    /// stay, because emoji and some languages need them.
    private static func mustGo(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .unassigned: true
        case .format: !isJoiner(scalar)
        default: false
        }
    }

    private static func isJoiner(_ scalar: Unicode.Scalar) -> Bool { scalar == "\u{200C}" || scalar == "\u{200D}" }

    private static func canStartAName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: false
        default: scalar != "." && !isJoiner(scalar)
        }
    }

    // MARK: Original names

    /// The name itself if it is safe already, for example with two spaces in a row.
    private static func safeName(from originalName: String) -> String {
        let name = originalName.precomposedStringWithCanonicalMapping
        let isSafe = !name.isEmpty && Length(name).fits(limit) && canStartAName(name.unicodeScalars.first!)
            && !name.unicodeScalars.contains {
                isPathSeparator($0) || mustGo($0) || $0.properties.generalCategory == .control
            }
        if isSafe { return name }
        let (base, fileExtension) = split(name)
        return nonEmpty(cut(sanitize(base), to: limit - Length(fileExtension))) + fileExtension
    }

    private static func nonEmpty(_ base: String) -> String { base.isEmpty ? "Document" : base }

    /// Splits before the last dot. Only ASCII letters and digits with at least one letter
    /// count as an extension, so `Rechnung 1.2` has none.
    private static func split(_ name: String) -> (base: String, fileExtension: String) {
        guard let match = name.wholeMatch(of: /(?s)(.+)(\.[A-Za-z0-9]{1,16})/),
              match.2.contains(where: \.isLetter)
        else { return (name, "") }
        return (String(match.1), String(match.2))
    }

    /// Models sometimes answer with a file name instead of a title.
    private static func safeTitle(_ title: String, without fileExtension: String) -> String {
        var safe = sanitize(title)
        while let end = safe.range(of: fileExtension, options: [.caseInsensitive, .anchored, .backwards]) {
            safe = trimmed(safe[..<end.lowerBound])
        }
        // A title that is only `.pdf` has lost its dot already.
        let isOnlyTheExtension = title.drop(while: \.isWhitespace).hasPrefix(".")
            && ("." + safe).caseInsensitiveCompare(fileExtension) == .orderedSame
        return isOnlyTheExtension ? "" : safe
    }

    // MARK: Length

    private struct Length {
        var characters, bytes: Int

        init(characters: Int, bytes: Int) {
            self.characters = characters
            self.bytes = bytes
        }

        init(_ text: some StringProtocol) {
            self.init(characters: text.count, bytes: text.decomposedStringWithCanonicalMapping.utf8.count)
        }

        func fits(_ room: Length) -> Bool { characters <= room.characters && bytes <= room.bytes }

        static func - (lhs: Length, rhs: Length) -> Length {
            Length(characters: lhs.characters - rhs.characters, bytes: lhs.bytes - rhs.bytes)
        }
    }

    /// Shortens text between two words, or inside a word if the last 30 characters have no
    /// boundary. Never splits a character. The result can be empty.
    private static func cut(_ text: String, to room: Length) -> String {
        var rest = room
        guard let end = text.indices.first(where: { index in
            rest = rest - Length(String(text[index]))
            return !Length(characters: 0, bytes: 0).fits(rest)
        }) else { return text }
        var result = text[..<end]
        if text[end] != " ", let space = result.suffix(30).lastIndex(of: " ") { result = result[..<space] }
        while let last = result.last, last == " " || last == "–" { result.removeLast() }
        return String(result)
    }

    private static func trimmed(_ text: Substring) -> String { text.trimmingCharacters(in: .whitespaces) }
}
