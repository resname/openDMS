/// How often the suggestions were right without a correction. Only decisions that count.
public struct DecisionStatistics: Equatable, Sendable {
    private static let enough = 30

    public let count, folderCorrect, dateCorrect, senderCorrect: Int

    public init(_ decisions: [Decision]) {
        let counting = decisions.filter(\.isActive)
        count = counting.count
        folderCorrect = counting.count(where: \.folderCorrect)
        dateCorrect = counting.count(where: \.dateCorrect)
        senderCorrect = counting.count(where: \.senderCorrect)
    }

    /// Whether the user has seen enough suggestions to judge them. The app never switches by itself.
    public var shouldOfferAutomaticFiling: Bool { count >= Self.enough }
}
