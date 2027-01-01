import Foundation
import OpenDMSCore
import Testing

private func decision(folder: Bool = true, date: Bool = true, sender: Bool = true, isActive: Bool = true) -> Decision {
    Decision(
        documentID: DocumentID(), folderID: FolderID(),
        metadata: DocumentMetadata(documentType: "", sender: nil, date: nil, referenceYear: nil, title: "", tags: []),
        folderCorrect: folder, dateCorrect: date, senderCorrect: sender, decidedAt: Date(), isActive: isActive)
}

@Test func offersAutomaticFilingAfter30Decisions() {
    let decisions = [decision(folder: false), decision(folder: false, date: false)] + (1...27).map { _ in decision() }
    let few = DecisionStatistics(decisions)
    #expect(few.count == 29 && !few.shouldOfferAutomaticFiling)
    let enough = DecisionStatistics(decisions + [decision(sender: false)])
    #expect(enough.count == 30 && enough.shouldOfferAutomaticFiling)
    #expect(enough.folderCorrect == 28 && enough.dateCorrect == 29 && enough.senderCorrect == 29)
}

@Test func countsOnlyDecisionsThatCount() {
    let statistics = DecisionStatistics((1...29).map { _ in decision() } + [decision(folder: false, isActive: false)])
    #expect(statistics.count == 29 && statistics.folderCorrect == 29 && !statistics.shouldOfferAutomaticFiling)
    #expect(DecisionStatistics([]).count == 0)
}
