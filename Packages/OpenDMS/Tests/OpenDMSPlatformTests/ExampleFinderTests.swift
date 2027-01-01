import Foundation
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

private func metadata(_ sender: String?, _ type: String, _ title: String) -> DocumentMetadata {
    DocumentMetadata(documentType: type, sender: sender, date: nil, referenceYear: nil, title: title, tags: [])
}

/// A library in which the user decides, with real files.
private struct Desk {
    let library = try! TestLibrary()
    var store: SQLiteStore { library.store }
    var finder: ExampleFinder { ExampleFinder(store: library.store) }

    /// Saves the decision before the move, so that a crash in between loses neither.
    func confirm(
        _ id: DocumentID, in folder: Folder, as metadata: DocumentMetadata, kind: JournalEntry.Kind = .filing
    ) async throws {
        var document = try #require(try store.document(id))
        document.metadata = metadata
        try store.save(document)
        try decide(id, folder, metadata)
        _ = try await library.services().filer.move(id, to: folder.id, subfolder: nil, name: "\(id.rawValue).pdf", kind: kind, trigger: .user)
    }

    /// The clock of the Mac can be changed at any time, so it must not matter.
    func decide(_ id: DocumentID, _ folder: Folder, _ metadata: DocumentMetadata, at date: Date = .distantPast) throws {
        try store.save(Decision(
            documentID: id, folderID: folder.id, metadata: metadata, folderCorrect: true, dateCorrect: true,
            senderCorrect: true, decidedAt: date))
    }

    func scan(_ text: String = "") async throws -> DocumentID {
        let id = try await library.addDocument(at: .inbox(name: "\(UUID()).pdf"))
        try store.saveText([PageText(page: 1, text: text, source: .ocr)], for: id)
        return id
    }

    @discardableResult
    func file(_ sender: String?, _ type: String, _ title: String, in folder: Folder, text: String = "") async throws -> DocumentID {
        let id = try await scan(text)
        try await confirm(id, in: folder, as: metadata(sender, type, title))
        return id
    }

    func undo(_ id: DocumentID) async throws {
        let undo = library.services().undo
        _ = try await undo.undo(try #require(try undo.undoableEntry(for: id)).id)
    }

    func titles(sender: String? = nil, text: String = "") throws -> [String] {
        try finder.examples(sender: sender, text: text).map(\.title)
    }
}

@Test func findsNoExamplesWithoutDecisions() async throws {
    let desk = Desk()
    _ = try await desk.scan("Hausrat")
    #expect(try desk.finder.examples(sender: "Musterhaus", text: "Hausrat").isEmpty)
    #expect(try desk.store.similarFiled(to: "Hausrat", limit: 9).isEmpty)
}

@Test func putsTheSameSenderFirstAndThenSimilarDocuments() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b
    try await desk.file("Nordlicht", "Brief", "Zählerstand", in: b, text: "Bitte Zählerstand und Fahrrad melden")
    try await desk.file("Radhaus", "Rechnung", "Fahrrad", in: b, text: "Fahrrad mit Klingel, Sattel und Pedale")
    try await desk.file("Musterhaus Versicherung AG", "Rechnung", "Hausrat", in: a, text: "Beitrag")
    try await desk.file("Amt", "Bescheid", "Ausweis", in: b, text: "Ausweis abholen")
    let examples = try desk.finder.examples(sender: "musterhaus versicherung", text: "Klingel und Sattel für das Fahrrad")
    #expect(examples == [
        FilingExample(sender: "Musterhaus Versicherung AG", documentType: "Rechnung", title: "Hausrat", folder: "A"),
        FilingExample(sender: "Radhaus", documentType: "Rechnung", title: "Fahrrad", folder: "B"),
        FilingExample(sender: "Nordlicht", documentType: "Brief", title: "Zählerstand", folder: "B"),
    ])
}

@Test func givesAtMostThreeDifferentExamplesNewestFirst() async throws {
    let desk = Desk()
    for title in ["Eins", "Zwei", "Drei", "Vier", "Vier"] { try await desk.file("Amt", "Brief", title, in: desk.library.a) }
    #expect(try desk.titles(sender: "Amt") == ["Vier", "Drei", "Zwei"])
}

/// Before the classification, nobody has said who the sender is.
@Test func findsAKnownSenderInTheText() async throws {
    let desk = Desk(), a = desk.library.a
    try await desk.file("Musterbank eG", "Auszug", "Bank", in: a)
    try await desk.file("Stadtwerke", "Brief", "Allgemein", in: a)
    try await desk.file("Stadtwerke Köln GmbH", "Rechnung", "Strom", in: a)
    try await desk.file("ING", "Auszug", "Konto", in: a)
    try await desk.file(nil, "Notiz", "Ohne", in: a)
    #expect(try desk.titles(text: "STADTWERKE KOLN\nIhre Rechnung\nBankverbindung: Musterbank") == ["Strom"])
    #expect(try desk.titles(text: "Musterbank eG, Auszug") == ["Bank"])
    #expect(try desk.titles(text: "Dipl.-Ing. Schmidt") == [])
    #expect(try desk.titles(text: "Stadtwerkefest") == [])
}

@Test func aCorrectedDocumentCountsWithItsNewFolder() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b
    let id = try await desk.file("Amt", "Brief", "Alt", in: a)
    try await desk.confirm(id, in: b, as: metadata("Amt", "Brief", "Neu"), kind: .correction)
    let expected = FilingExample(sender: "Amt", documentType: "Brief", title: "Neu", folder: "B")
    #expect(try desk.finder.examples(sender: "Amt", text: "") == [expected])
    #expect(try desk.store.decisions().map(\.isActive) == [false, true])

    // Back in the first folder, what the user said about it counts again.
    try await desk.undo(id)
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Alt"])
    #expect(try desk.store.decisions().map(\.isActive) == [true, false])
    try await desk.undo(id)
    #expect(try desk.store.confirmedFilings().isEmpty)
}

@Test func anUndoneFilingNoLongerCounts() async throws {
    let desk = Desk(), text = "Fahrrad mit Klingel"
    let id = try await desk.file("Amt", "Brief", "Titel", in: desk.library.a, text: text)
    #expect(try desk.store.similarFiled(to: text, limit: 9) == [id])
    try await desk.undo(id)
    #expect(try desk.titles(sender: "Amt", text: text) == [])
    #expect(try desk.store.similarFiled(to: text, limit: 9).isEmpty)
    #expect(try DecisionStatistics(desk.store.decisions()).count == 0)
}

/// Otherwise the app would learn from its own mistakes.
@Test func learnsNothingFromAutomaticFilings() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b, filer = desk.library.services().filer
    func fileAutomatically(_ id: DocumentID) async throws {
        var document = try #require(try desk.store.document(id))
        document.state = .pending
        try desk.store.save(document)
        _ = try await filer.move(id, to: a.id, subfolder: nil, name: "\(id.rawValue).pdf", kind: .filing, trigger: .automatic)
    }
    let id = try await desk.scan("Fahrrad")
    try await fileAutomatically(id)
    #expect(try desk.store.confirmedFilings().isEmpty && desk.store.similarFiled(to: "Fahrrad", limit: 9).isEmpty)
    // The user corrects it, and takes that back. The app's own choice still proves nothing.
    try await desk.confirm(id, in: b, as: metadata("Amt", "Brief", "Titel"), kind: .correction)
    #expect(try desk.store.confirmedFilings().map(\.folderID) == [b.id])
    try await desk.undo(id)
    #expect(try desk.store.confirmedFilings().isEmpty)

    // The user confirmed a filing that failed, and the app filed the document later by itself.
    let failed = try await desk.scan()
    try desk.decide(failed, a, metadata("Amt", "Brief", "Titel"), at: .distantFuture)
    #expect(try desk.store.confirmedFilings().isEmpty)
    try await fileAutomatically(failed)
    #expect(try desk.store.confirmedFilings().isEmpty)
    // Until the user says that this was right.
    try desk.decide(failed, a, metadata("Amt", "Brief", "Titel"))
    #expect(try desk.store.confirmedFilings().map(\.documentID) == [failed])
}

/// The disk lost the move, so the document is in review again.
@Test func aLostMoveDoesNotCount() async throws {
    let desk = Desk(), library = desk.library
    let id = try await desk.file("Amt", "Brief", "Titel", in: library.a)
    let name = try #require(try desk.store.journal(for: id).first?.source), folders = try desk.store.folders()
    let old = try #require(library.roots.url(for: name, folders: folders))
    try library.moveByHand("A/\(id.rawValue).pdf", to: "_Inbox/\(old.lastPathComponent)")
    #expect(try desk.store.confirmedFilings().count == 1)
    let store = try library.restartedStore()
    _ = try await library.services(store: store).recovery.run()
    #expect(try store.document(id)?.state == .review)
    #expect(try store.confirmedFilings().isEmpty && store.decisions().map(\.isActive) == [false])
}

/// The user said that the first folder was wrong. That stays true if the file could not be moved.
@Test func aReplacedDecisionDoesNotComeBackIfTheCorrectionFails() async throws {
    let desk = Desk(), library = desk.library, id = try await desk.file("Amt", "Brief", "Alt", in: library.a)
    let new = metadata("Amt", "Brief", "Neu"), name = "\(id.rawValue).pdf"
    func expectNothing(_ comment: Comment) throws {
        #expect(try desk.store.confirmedFilings().isEmpty, comment)
        #expect(try desk.store.similarFiled(to: "", limit: 9).isEmpty, comment)
        #expect(try desk.store.decisions().allSatisfy { !$0.isActive }, comment)
    }

    try library.files.makePlaceholder(library.url.appending(path: "A/\(name)"))
    await #expect(throws: FilingError.store(.notLocal)) { try await desk.confirm(id, in: library.b, as: new, kind: .correction) }
    try expectNothing("only in iCloud")
    library.files.state.withLock { $0.placeholders = [] }

    try desk.decide(id, library.b, new)
    let interrupted = try library.plan(id, to: .folder(library.b.id, path: name), kind: .correction)
    try expectNothing("open")
    #expect(try await library.services().recovery.run() == [.leftInPlace(interrupted.id)])
    #expect(try desk.store.document(id)?.state == .filed)
    try expectNothing("interrupted")

    // It counts as soon as the user gets it done.
    try await desk.confirm(id, in: library.b, as: new, kind: .correction)
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Neu"])

    // Neither here nor there, and later back at the old place.
    try desk.decide(id, library.a, metadata("Amt", "Brief", "Wieder"))
    _ = try library.plan(id, to: .folder(library.a.id, path: name), kind: .correction)
    let outside = library.root.appending(path: name)
    try FileManager.default.moveItem(at: library.url.appending(path: "B/\(name)"), to: outside)
    _ = try await library.services().recovery.run()
    #expect(try desk.store.document(id)?.state == .missing)
    try expectNothing("missing")
    var document = try #require(try desk.store.document(id))
    document.state = .filed
    try desk.store.save(document)
    try expectNothing("back at the old place")
}

/// A correction that was taken back, and one that failed after it.
@Test func onlyTheNewestDecisionThatWasNotUndoneCanCount() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b
    let id = try await desk.file("Amt", "Brief", "Eins", in: a)
    try await desk.confirm(id, in: b, as: metadata("Amt", "Brief", "Zwei"), kind: .correction)
    try await desk.undo(id)
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Eins"])
    try desk.decide(id, b, metadata("Amt", "Brief", "Drei"))
    #expect(try desk.store.confirmedFilings().isEmpty)
    try await desk.confirm(id, in: b, as: metadata("Amt", "Brief", "Vier"), kind: .correction)
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Vier"])
}

/// Each undo takes back one decision, also if two of them are about the same folder.
@Test func undoneCorrectionsBringBackOneDecisionAfterTheOther() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b
    let id = try await desk.file("Amt", "Brief", "Eins", in: a)
    try await desk.confirm(id, in: b, as: metadata("Amt", "Brief", "Zwei"), kind: .correction)
    try await desk.confirm(id, in: a, as: metadata("Amt", "Brief", "Drei"), kind: .correction)
    for title in ["Drei", "Zwei", "Eins"] {
        #expect(try desk.store.confirmedFilings().map(\.title) == [title])
        try await desk.undo(id)
    }
    #expect(try desk.store.confirmedFilings().isEmpty)
}

/// Nobody knows yet where the document will be.
@Test func anInterruptedUndoCountsOnlyWhenItIsSettled() async throws {
    let desk = Desk(), library = desk.library, id = try await desk.file("Amt", "Brief", "Titel", in: library.a)
    let filing = try #require(try desk.store.journal(for: id).first).id
    let undo = try library.plan(id, to: .inbox(name: "Scan.pdf"), kind: .undo, undoes: filing)
    #expect(try desk.store.confirmedFilings().isEmpty)
    #expect(try desk.store.decisions().map(\.isActive) == [false])
    #expect(try await library.services().recovery.run() == [.leftInPlace(undo.id)])
    #expect(try desk.store.confirmedFilings().map(\.title) == ["Titel"])

    _ = try library.plan(id, to: .inbox(name: "Scan.pdf"), kind: .undo, undoes: filing)
    try library.moveByHand("A/\(id.rawValue).pdf", to: "_Inbox/Scan.pdf")
    #expect(try desk.store.confirmedFilings().isEmpty)
    _ = try await library.services().recovery.run()
    #expect(try desk.store.document(id)?.state == .review && desk.store.confirmedFilings().isEmpty)
}

/// For example because another file was found at its place after a crash.
@Test func aDocumentInReviewDoesNotCount() async throws {
    let desk = Desk(), id = try await desk.file("Amt", "Brief", "Titel", in: desk.library.a)
    var document = try #require(try desk.store.document(id))
    for (state, count) in [(DocumentState.review, 0), (.missing, 0), (.filed, 1)] {
        document.state = state
        try desk.store.save(document)
        #expect(try desk.store.confirmedFilings().count == count, "\(state)")
    }
}

@Test func anInactiveFolderNeverAppears() async throws {
    let desk = Desk(), text = "Fahrrad mit Klingel"
    try await desk.file("Amt", "Brief", "Titel", in: desk.library.a, text: text)
    var folder = desk.library.a
    folder.isActive = false
    try desk.store.save(folder)
    #expect(try desk.titles(sender: "Amt", text: text) == [])
    #expect(try desk.store.similarFiled(to: text, limit: 9).isEmpty)
    #expect(try desk.store.confirmedFilings().folders(sender: "Amt", type: "Brief") == .none)
    // The suggestion was still right.
    #expect(try DecisionStatistics(desk.store.decisions()).count == 1)
}

/// A document that is processed again is in the index already.
@Test func similarDocumentsAreNotHiddenByTheNewOne() async throws {
    let desk = Desk()
    let similar = try await desk.file("Radhaus", "Rechnung", "Fahrrad", in: desk.library.a, text: "Fahrrad mit Klingel")
    try await desk.file("Amt", "Bescheid", "Ausweis", in: desk.library.a, text: "Ausweis abholen")
    let text = (0..<300).map { "wort\($0)" }.joined(separator: " ") + " Klingel Straße"
    _ = try await desk.scan(text)
    #expect(try desk.store.similarFiled(to: text, limit: 9) == [similar])
    #expect(try desk.store.similarFiled(to: text, limit: 0).isEmpty)
    #expect(try desk.store.similarFiled(to: "\"* - AND", limit: 9).isEmpty)
}

@Test func knowsWhereDocumentsOfASenderAndTypeGo() async throws {
    let desk = Desk(), a = desk.library.a, b = desk.library.b
    try await desk.file("Musterhaus Versicherung AG", "Rechnung", "Eins", in: a)
    try await desk.file("MUSTERHAUS VERSICHERUNG", "rechnung ", "Zwei", in: b)
    try await desk.file("Musterhaus Versicherung AG", "Kündigung", "Drei", in: b)
    try await desk.file("Nordlicht", "Rechnung", "Vier", in: b)
    try await desk.file(nil, "Rechnung", "Fünf", in: b)
    try await desk.file("Nordlicht", "", "Sechs", in: b)
    let filings = try desk.store.confirmedFilings()
    func certain(_ folders: FolderID...) -> EarlierFilings { EarlierFilings(confirming: folders, possible: folders) }
    #expect(filings.folders(sender: "Musterhaus Versicherung", type: "Rechnung") == certain(b.id, a.id))
    #expect(filings.folders(sender: "Musterhaus Versicherung", type: "KUNDIGUNG") == certain(b.id))
    #expect(filings.folders(sender: "Nordlicht", type: "") == .none)
    #expect(filings.folders(sender: "", type: "Rechnung") == .none)
}

/// What decides about filing alone must not take one sender for another. One that may be the same
/// can still speak against it.
@Test(arguments: [("Köhler", "Kohler"), ("Hellermann", "Hallermann"), ("Hellermann", "Kellermann"), ("Finanzamt Köln", "Finanzamt Köin")])
func neverMergesSendersForAutomaticFiling(sender: String, other: String) throws {
    let folder = FolderID()
    let filings = [ConfirmedFiling(documentID: DocumentID(), folderID: folder, sender: other, documentType: "Brief", title: "")]
    let possible = SenderMatcher.same(sender, other) ? [folder] : []
    #expect(filings.folders(sender: sender, type: "Brief") == EarlierFilings(confirming: [], possible: possible))
    #expect(filings.folders(sender: other, type: "Brief") == EarlierFilings(confirming: [folder], possible: [folder]))
    #expect(filings.folders(sender: "KOEHLER", type: "Brief").confirming.isEmpty)
}

@Test func keepsSuggestionsAndDecisions() async throws {
    let desk = Desk(), id = try await desk.scan(), store = desk.store
    #expect(try store.latestSuggestion(for: id) == nil)
    var metadata = metadata("Müller", "Brief", "Titel \"1\"")
    metadata.date = CalendarDate(iso: "2026-03-14")
    metadata.referenceYear = 2025
    metadata.tags = ["eins", "zwei"]
    func suggestion(_ suggestion: Suggestion?) -> StoredSuggestion {
        StoredSuggestion(
            documentID: id, suggestion: suggestion, modelID: "model", promptVersion: "en-1", seconds: 1.5, createdAt: desk.library.tick())
    }
    for stored in [suggestion(nil), suggestion(Suggestion(metadata: metadata, folderName: "A", suggestedFolder: nil)), suggestion(nil)] {
        try store.save(stored)
        #expect(try store.latestSuggestion(for: id) == stored)
    }

    try await desk.confirm(id, in: desk.library.a, as: metadata)
    var decision = Decision(
        documentID: id, folderID: desk.library.a.id, metadata: metadata, folderCorrect: true, dateCorrect: false,
        senderCorrect: true, decidedAt: desk.library.tick(), isActive: false)
    // One that never counted does not replace the one before.
    try store.save(decision)
    #expect(try desk.library.reopenedStore().decisions().map(\.isActive) == [true, false])
    #expect(try store.decisions().last == decision)
    decision.isActive = true
    try store.save(decision)
    #expect(try store.decisions().map(\.isActive) == [false, false, true] && store.decisions().last == decision)
}
