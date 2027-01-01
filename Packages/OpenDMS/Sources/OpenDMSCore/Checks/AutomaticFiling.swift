/// Where the user filed earlier documents of a sender and type, one entry per document.
///
/// Only what the user confirmed or corrected counts, never what the app filed alone, or a mistake
/// would confirm itself. Decisions that were undone do not count either.
public struct EarlierFilings: Equatable, Sendable {
    /// Certainly the same sender and type, see `AutomaticFiling.isSameKind`. Only these can
    /// speak for filing a document alone.
    public let confirming: [FolderID]
    /// Also senders that were probably only read differently, see
    /// `AutomaticFiling.isPossiblySameKind`. These can only speak against it.
    public let possible: [FolderID]

    public static let none = EarlierFilings(confirming: [], possible: [])

    public init(confirming: [FolderID], possible: [FolderID]) {
        self.confirming = confirming
        self.possible = possible
    }
}

/// The checks cannot see a wrong folder. So the app files alone only what the user has decided before.
public enum AutomaticFiling {
    /// Two, because a single decision can be a slip.
    static let neededDecisions = 2

    /// Whether the user has put enough documents of the same sender and type into this folder, and
    /// none into another one, also none that is only possibly of the same sender.
    public static func isConfirmed(_ folder: FolderID, by decisions: EarlierFilings) -> Bool {
        decisions.confirming.count >= neededDecisions
            && (decisions.confirming + decisions.possible).allSatisfy { $0 == folder }
    }

    /// Whether two documents count as the same sender and type. A sender with one other letter can
    /// be somebody else, and another word for the same type is another type: the app then asks once
    /// more.
    public static func isSameKind(_ a: DocumentMetadata, _ b: DocumentMetadata) -> Bool {
        guard let senderA = a.sender.flatMap(SenderMatcher.filingKey), let senderB = b.sender.flatMap(SenderMatcher.filingKey)
        else { return false }
        return senderA == senderB && isSameType(a, b)
    }

    /// The same, but the sender may have been misread. Enough to ask, never enough to file alone.
    public static func isPossiblySameKind(_ a: DocumentMetadata, _ b: DocumentMetadata) -> Bool {
        guard let senderA = a.sender, let senderB = b.sender else { return false }
        return isSameKind(a, b) || SenderMatcher.same(senderA, senderB) && isSameType(a, b)
    }

    private static func isSameType(_ a: DocumentMetadata, _ b: DocumentMetadata) -> Bool {
        let type = SenderMatcher.normalize(a.documentType)
        return !type.isEmpty && type == SenderMatcher.normalize(b.documentType)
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
