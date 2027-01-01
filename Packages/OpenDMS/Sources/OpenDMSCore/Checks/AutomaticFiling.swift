/// The checks cannot see a wrong folder. So the app files alone only what the user has decided before.
public enum AutomaticFiling {
    /// Two, because a single decision can be a slip.
    static let neededDecisions = 2

    /// Whether the user has put enough documents of the same sender and type into this folder, and
    /// none into another one.
    ///
    /// - Parameter decisions: The folders of earlier documents, one entry per document. Only what
    ///   the user confirmed or corrected counts, never what the app filed alone, or a mistake would
    ///   confirm itself.
    public static func isConfirmed(_ folder: FolderID, by decisions: [FolderID]) -> Bool {
        decisions.count >= neededDecisions && decisions.allSatisfy { $0 == folder }
    }

    /// Whether two documents count as the same sender and type. A sender with one other letter can
    /// be somebody else, and another word for the same type is another type: the app then asks once
    /// more.
    public static func isSameKind(_ a: DocumentMetadata, _ b: DocumentMetadata) -> Bool {
        guard let key = kind(sender: a.sender, type: a.documentType) else { return false }
        return key == kind(sender: b.sender, type: b.documentType)
    }

    /// `nil` if the sender or the type says nothing. Then no other document is of the same kind.
    static func kind(sender: String?, type: String) -> [String]? {
        let type = SenderMatcher.normalize(type)
        guard let sender = sender.flatMap(SenderMatcher.filingKey), !type.isEmpty else { return nil }
        return [sender, type]
    }
}

extension Analysis {
    /// Why the app has to ask the user. Empty: it may file the document alone.
    ///
    /// - Parameter automaticFiling: The user's setting.
    public func reasonsToAsk(automaticFiling: Bool) -> [ReviewReason] {
        if !reasons.isEmpty { return reasons }
        if !automaticFiling { return [.needsConfirmation] }
        return isConfirmedKind ? [] : [.firstOfItsKind]
    }
}
