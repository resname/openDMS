public struct CheckThresholds: Sendable {
    /// Letters and digits in the text.
    public var minimumCharacters: Int
    /// How alike two words must be to count as the same word, from 0 to 1.
    public var senderSimilarity: Double
    /// From how many earlier documents on the user's habit counts.
    public var contradictingFilings: Int

    public init(
        minimumCharacters: Int = 40, senderSimilarity: Double = SenderMatcher.usualSimilarity, contradictingFilings: Int = 2
    ) {
        self.minimumCharacters = minimumCharacters
        self.senderSimilarity = senderSimilarity
        self.contradictingFilings = contradictingFilings
    }
}

public struct CheckInput: Sendable {
    public let suggestion: Suggestion
    /// The folder that the model chose. `nil` if it chose none.
    public let folder: Folder?
    /// The whole recognized text, not only the excerpt that the model saw.
    public let text: String
    public let today: CalendarDate
    public let sameSenderAndType: EarlierFilings
    public let duplicateOf: DocumentID?
    public let hasConflict: Bool

    public init(
        suggestion: Suggestion, folder: Folder?, text: String, today: CalendarDate, sameSenderAndType: EarlierFilings,
        duplicateOf: DocumentID?, hasConflict: Bool
    ) {
        self.suggestion = suggestion
        self.folder = folder
        self.text = text
        self.today = today
        self.sameSenderAndType = sameSenderAndType
        self.duplicateOf = duplicateOf
        self.hasConflict = hasConflict
    }
}

/// Compares the answer of the model with facts.
public struct DocumentChecker: Sendable {
    /// In UTF-16. The longest in the 193 letters of the evaluation are 348 and 74.
    static let longestLine = 2000, longestWord = 500

    private let thresholds: CheckThresholds

    public init(thresholds: CheckThresholds = .init()) { self.thresholds = thresholds }

    /// Everything that speaks against the suggestion. Empty: nothing was found, which does not
    /// prove that the folder is right.
    ///
    /// Takes long for a long text. If its task is cancelled, it ends soon, and the result says nothing.
    public func reasons(for input: CheckInput) -> [ReviewReason] {
        var reasons: [ReviewReason] = []
        if input.folder == nil { reasons.append(.noFolderFits) }
        if hasTooLittleText(input.text) { reasons.append(.tooLittleText) }
        if Self.isCheckable(input.text) {
            reasons += dateReasons(input)
            reasons += senderReasons(input)
            reasons += yearReasons(input)
        } else {
            reasons.append(.checksIncomplete)
        }
        if let folder = usualFolder(input) { reasons.append(.contradictsPastFiling(usualFolder: folder)) }
        if let document = input.duplicateOf { reasons.append(.duplicate(of: document)) }
        if input.hasConflict { reasons.append(.iCloudConflict) }
        return reasons
    }

    /// Whether so little was recognized that no answer of a model could be trusted.
    public func hasTooLittleText(_ text: String) -> Bool {
        text.count { $0.isLetter || $0.isNumber } < thresholds.minimumCharacters
    }

    /// The time that the patterns need grows with the square of a line or word.
    private static func isCheckable(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).allSatisfy { line in
            line.utf16.count <= longestLine
                && line.split(whereSeparator: \.isWhitespace).allSatisfy { $0.utf16.count <= longestWord }
        }
    }

    private func dateReasons(_ input: CheckInput) -> [ReviewReason] {
        guard let date = input.suggestion.metadata.date else { return [.dateMissing] }
        var reasons: [ReviewReason] = []
        if date > input.today { reasons.append(.dateInFuture) }
        if !DateNotations.occurs(date, in: input.text) { reasons.append(.dateNotInText) }
        if reasons.isEmpty, DateOfIssue.isDoubtful(date, in: input.text, today: input.today) { reasons.append(.dateDoubtful) }
        return reasons
    }

    private func senderReasons(_ input: CheckInput) -> [ReviewReason] {
        guard let sender = input.suggestion.metadata.sender, !SenderMatcher.normalize(sender).isEmpty
        else { return [.senderMissing] }
        if !SenderMatcher.occurs(sender, in: input.text, similarity: thresholds.senderSimilarity) { return [.senderNotInText] }
        let words = SenderMatcher.normalize(sender).split(separator: " ").map(String.init)
        let trades = words.filter(Self.trades.contains)
        // Two trades are a name: `Markt-Apotheke`, `Stadt-Sparkasse`.
        let isGeneral = trades.count < 2 && words.allSatisfy { Self.trades.contains($0) || Self.departments.contains($0) }
        return isGeneral ? [.senderDoubtful] : []
    }

    /// General words for who wrote. Alone they do not say a name, and every other pharmacy would
    /// have the same one. Offices are missing here: a household has one `Finanzamt`.
    private static let trades: Set = [
        "apotheke", "praxis", "arztpraxis", "zahnarztpraxis", "klinik", "krankenhaus", "labor", "tankstelle", "werkstatt",
        "autohaus", "supermarkt", "baumarkt", "markt", "restaurant", "hotel", "bank", "sparkasse", "versicherung",
        "krankenkasse", "verein", "schule", "kita", "stadt", "gemeinde",
    ]

    private static let departments: Set = [
        "der", "die", "das", "ihr", "ihre", "eure", "fur", "und", "of", "the", "freie", "abteilung", "referat", "sachgebiet", "team",
        "leitung", "geschaftsfuhrung", "geschaftsfuhrer", "vorstand", "verwaltung", "hausverwaltung", "immobilienverwaltung",
        "personalabteilung", "personalwesen", "personal", "buchhaltung", "rechnungsstelle", "kundenservice", "kundendienst",
        "schadenabteilung", "vertrieb", "filiale", "burgermeister", "burgermeisterin", "oberburgermeister", "stadtverwaltung",
        "arzt", "arztin", "oberarzt", "oberarztin", "vermieter", "vermieterin", "handler", "verkaufer", "arbeitgeber",
        "absender", "head", "people", "department", "hr", "human", "resources", "customer", "service", "accounts",
        "management", "office", "manager",
    ]

    private func yearReasons(_ input: CheckInput) -> [ReviewReason] {
        guard input.folder?.subfolderPerYear == true else { return [] }
        guard let year = input.suggestion.metadata.referenceYear else { return [.yearMissing] }
        if !YearFinder.occurs(year, in: input.text) { return [.yearNotInText] }
        let date = input.suggestion.metadata.date
        return TaxYear.isDoubtful(year, dateOfIssue: date, in: input.text) ? [.yearDoubtful] : []
    }

    /// The folder that the user prefers, if the suggested one was never used. The most common
    /// one, or the first of several equally common ones.
    private func usualFolder(_ input: CheckInput) -> FolderID? {
        let earlier = input.sameSenderAndType.possible
        guard let folder = input.folder, earlier.count >= thresholds.contradictingFilings, !earlier.contains(folder.id)
        else { return nil }
        let counts = Dictionary(earlier.map { ($0, 1) }, uniquingKeysWith: +)
        let highest = counts.values.max()
        return earlier.first { counts[$0] == highest }
    }
}
