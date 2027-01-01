import Foundation
import OpenDMSCore
import Testing

private let insurance = FolderID()
private let car = FolderID()

private func isConfirmed(_ confirming: [FolderID], possible: [FolderID] = []) -> Bool {
    AutomaticFiling.isConfirmed(insurance, by: EarlierFilings(confirming: confirming, possible: confirming + possible))
}

@Test func filesAloneOnlyWhatTheUserConfirmedTwice() {
    #expect(!isConfirmed([]))
    #expect(!isConfirmed([insurance]))
    #expect(isConfirmed([insurance, insurance]))
    #expect(isConfirmed([insurance, insurance, insurance]))
}

@Test func oneDecisionForAnotherFolderIsEnoughToAsk() {
    #expect(!isConfirmed([car, car]))
    #expect(!isConfirmed([insurance, insurance, insurance, car]))
}

/// A sender that was read a little differently cannot confirm, but it can contradict.
@Test func aSimilarSenderCanOnlyContradict() {
    #expect(!isConfirmed([insurance], possible: [insurance, insurance]))
    #expect(!isConfirmed([insurance, insurance], possible: [car]))
    #expect(isConfirmed([insurance, insurance], possible: [insurance]))
    // Also if the caller forgot to repeat them.
    #expect(!AutomaticFiling.isConfirmed(insurance, by: EarlierFilings(confirming: [insurance, insurance, car], possible: [])))
}

@Test func comparesSenderAndType() {
    func document(_ sender: String?, _ type: String) -> DocumentMetadata {
        DocumentMetadata(documentType: type, sender: sender, date: nil, referenceYear: nil, title: "", tags: [])
    }
    let bill = document("Müller GmbH", "Rechnung")
    #expect(AutomaticFiling.isSameKind(bill, document("MÜLLER", "rechnung")))
    #expect(!AutomaticFiling.isSameKind(bill, document("Müller Nord GmbH", "Rechnung")))
    #expect(!AutomaticFiling.isSameKind(bill, document("Müller GmbH", "Stromrechnung")))
    // One letter can be another company, and so can a lost umlaut.
    #expect(!AutomaticFiling.isSameKind(document("Kellermann", "Rechnung"), document("Hellermann", "Rechnung")))
    #expect(!AutomaticFiling.isSameKind(bill, document("Muller GmbH", "Rechnung")))
    #expect(!AutomaticFiling.isSameKind(document(nil, "Rechnung"), document(nil, "Rechnung")))
    #expect(!AutomaticFiling.isSameKind(document("Müller", ""), document("Müller", "")))
}

@Test func aMisreadSenderIsPossiblyTheSame() {
    func document(_ sender: String?, _ type: String) -> DocumentMetadata {
        DocumentMetadata(documentType: type, sender: sender, date: nil, referenceYear: nil, title: "", tags: [])
    }
    let bill = document("Versandhaus Müller GmbH", "Rechnung")
    for sender in ["Versandhaus Müller", "Versandhaus Muller", "Versandhaue Müller", "VERSANDHAUS MUELLER"] {
        #expect(AutomaticFiling.isPossiblySameKind(bill, document(sender, "rechnung")), "\(sender)")
    }
    #expect(!AutomaticFiling.isPossiblySameKind(bill, document("Versandhaus Schmidt", "Rechnung")))
    #expect(!AutomaticFiling.isPossiblySameKind(bill, document("Versandhaus Müller", "Mahnung")))
    #expect(!AutomaticFiling.isPossiblySameKind(document(nil, "Rechnung"), document(nil, "Rechnung")))
    #expect(!AutomaticFiling.isPossiblySameKind(document("Müller", ""), document("Müller", "")))
}

private func analysis(_ reasons: [ReviewReason], isConfirmedKind: Bool) -> Analysis {
    Analysis(pages: [], suggestion: nil, reasons: reasons, isConfirmedKind: isConfirmedKind, attempts: 1, duration: .zero)
}

@Test func asksUnlessEverythingSpeaksForFiling() {
    #expect(analysis([], isConfirmedKind: true).reasonsToAsk(automaticFiling: true) == [])
    #expect(analysis([], isConfirmedKind: false).reasonsToAsk(automaticFiling: true) == [.firstOfItsKind])
    // The switch is off.
    #expect(analysis([], isConfirmedKind: true).reasonsToAsk(automaticFiling: false) == [.needsConfirmation])
    #expect(analysis([], isConfirmedKind: false).reasonsToAsk(automaticFiling: false) == [.needsConfirmation])
}

/// A problem says more than the two reasons that are none.
@Test(arguments: [true, false], [true, false])
func showsOnlyTheProblemsIfThereAreAny(isConfirmedKind: Bool, automaticFiling: Bool) {
    let result = analysis([.dateMissing, .senderMissing], isConfirmedKind: isConfirmedKind)
    #expect(result.reasonsToAsk(automaticFiling: automaticFiling) == [.dateMissing, .senderMissing])
}
