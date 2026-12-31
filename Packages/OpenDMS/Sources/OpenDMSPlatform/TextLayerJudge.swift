/// Tells real text in a PDF from the garbage that some scan apps and broken fonts leave.
public enum TextLayerJudge {
    public static func isUsable(_ text: String) -> Bool {
        var visible = 0, readable = 0, unknown = 0
        for character in text where !character.isWhitespace {
            let categories = character.unicodeScalars.map(\.properties.generalCategory)
            // For example soft hyphens. Control characters count as visible, because a font
            // with a broken mapping gives them instead of letters.
            if categories.allSatisfy({ $0 == .format }) { continue }
            visible += 1
            if character.isLetter || character.isNumber { readable += 1 }
            if character.unicodeScalars.contains("\u{FFFD}") || categories.contains(.privateUse) { unknown += 1 }
        }
        return readable >= 40 && unknown * 100 <= visible * 2 && readable * 100 >= visible * 60
    }
}
