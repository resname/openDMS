import Foundation
@testable import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

func letterMetadata(
    sender: String? = "Musterhaus Versicherung AG", type: String = "Rechnung", date: String? = "2026-03-14", year: Int? = 2025,
    title: String = "Beitragsrechnung", tags: [String] = ["Beitrag"]
) -> DocumentMetadata {
    DocumentMetadata(
        documentType: type, sender: sender, date: date.flatMap(CalendarDate.init(iso:)), referenceYear: year, title: title, tags: tags)
}

/// The user in front of the review list, with real files and without an engine.
struct ReviewDesk: Sendable {
    let library: TestLibrary
    let parts: EngineParts
    let review: ReviewService
    let undo: UndoService
    let folders: FolderService
    var store: SQLiteStore { library.store }

    init(_ library: TestLibrary, files: (any FileStore)? = nil, store: (any Store)? = nil) {
        self.library = library
        parts = library.parts(store: store, files: files)
        review = ReviewService(parts, storeChanged: { _ in })
        undo = UndoService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
        folders = FolderService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
    }

    init() throws { self.init(try TestLibrary()) }

    /// A document that waits for the user, with the answer of the model.
    func scan(
        _ name: String = "Scan 1.pdf", _ number: Int = 1, suggesting folder: String? = "A", newFolder: String? = nil,
        reasons: [ReviewReason] = [.needsConfirmation]
    ) async throws -> DocumentID {
        let id = try await library.addDocument(at: .inbox(name: name), content: letter(number))
        try change(id) {
            $0.metadata = letterMetadata()
            $0.reasons = reasons
        }
        try store.save(StoredSuggestion(
            documentID: id, suggestion: Suggestion(metadata: letterMetadata(), folderName: folder, suggestedFolder: newFolder),
            modelID: "model", promptVersion: "1", seconds: 1, createdAt: Date()))
        return id
    }

    func change(_ id: DocumentID, _ change: (inout Document) -> Void) throws {
        var document = try document(id)
        change(&document)
        try store.save(document)
    }

    func document(_ id: DocumentID, sourceLocation: SourceLocation = #_sourceLocation) throws -> Document {
        try #require(try store.document(id), sourceLocation: sourceLocation)
    }

    @discardableResult
    func confirm(_ id: DocumentID, in folder: Folder? = nil, _ metadata: DocumentMetadata = letterMetadata()) async throws -> Document {
        try await review.confirm(id, Confirmation(folder: .existing((folder ?? library.a).id), metadata: metadata))
    }

    @discardableResult
    func correct(_ id: DocumentID, in folder: Folder? = nil, _ metadata: DocumentMetadata = letterMetadata()) async throws -> Document {
        try await review.correct(id, Confirmation(folder: .existing((folder ?? library.a).id), metadata: metadata))
    }

    /// As the engine does it, into `A`.
    func fileAlone(_ id: DocumentID) async throws {
        try change(id) { ($0.state, $0.reasons) = (.pending, []) }
        _ = try await parts.filer.move(
            id, to: library.a.id, subfolder: nil, name: letterName, kind: .filing, trigger: .automatic)
    }

    func undoNewest(_ id: DocumentID) async throws -> Document {
        try await undo.undo(try #require(try undo.undoableEntry(for: id)).id)
    }

    var librarian: Librarian {
        Librarian(
            files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer, recognizer: PlainTextRecognizer(),
            clock: library.tick)
    }

    /// Runs something that must be refused without any effect on files, folders, journal and decisions.
    func expectNoMove(
        _ error: some Error & Equatable, sourceLocation: SourceLocation = #_sourceLocation, _ work: () async throws -> Void
    ) async throws {
        let paths = library.paths(), before = library.checksums(), journal = try store.journal(before: nil, limit: 99)
        // Looking for the folders can find out their file IDs.
        let folders = try store.folders().map(\.path), decisions = try store.decisions().count
        await #expect(throws: error, sourceLocation: sourceLocation) { try await work() }
        #expect(library.paths() == paths && library.checksums() == before, sourceLocation: sourceLocation)
        #expect(try store.journal(before: nil, limit: 99) == journal, sourceLocation: sourceLocation)
        #expect(try store.folders().map(\.path) == folders && store.decisions().count == decisions, sourceLocation: sourceLocation)
    }
}
