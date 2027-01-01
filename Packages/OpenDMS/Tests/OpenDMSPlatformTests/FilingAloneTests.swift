import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// Whether a document may be filed without the user is decided at the moment of its move. What the user
/// does before that always counts.

private func decision(_ document: Document, _ folder: FolderID) throws -> Decision {
    Decision(
        documentID: document.id, folderID: folder, metadata: try #require(document.metadata), folderCorrect: false,
        dateCorrect: true, senderCorrect: true, decidedAt: Date())
}

enum Meanwhile: CaseIterable { case nothing, settingOff, correction, filedByUser, leftInInbox, edited, folderRemoved, subfolders }

/// Another app keeps the file of a move that the user has asked for. Everything that wants to move or
/// save something waits behind it, also the answer of the model.
@Test(arguments: Meanwhile.allCases)
func decidesWhenItsTurnComes(_ meanwhile: Meanwhile) async throws {
    let library = try TestLibrary(), store = library.store, b = library.b.id, gate = AsyncStream.makeStream(of: Never.self)
    let isOn = Mutex(true), isHeld = Mutex(false), filer = Mutex<Filer?>(nil)
    try await library.confirmLetters(3)
    let earlier = try store.documents(in: [.filed])[0]
    let files = TestFiles(beforeMove: { _, _ in
        if isHeld.withLock({ let old = $0; $0 = false; return old }) { for await _ in gate.stream {} }
    })
    let model = ModelStub { _ in
        let filer = filer.withLock { $0! }
        isHeld.withLock { $0 = true }
        if meanwhile == .correction { try store.save(decision(earlier, b)) }
        let target = meanwhile == .correction ? b : library.a.id
        Task { _ = try? await filer.move(earlier.id, to: target, subfolder: nil, name: "earlier.pdf", kind: .correction, trigger: .user) }
        while await filer.runningMove == nil { try await Task.sleep(for: .milliseconds(2)) }
        return letterAnswer(year: meanwhile == .subfolders ? "" : "2025")
    }
    let parts = library.parts(files: files, model: model, alone: { isOn.withLock { $0 } })
    filer.withLock { $0 = parts.filer }
    let id = try await library.addDocument(content: letter(), state: .pending)
    let folders = FolderService(files: files, store: store, roots: parts.roots, filer: parts.filer)
    let work = Task { try await DocumentProcessor(parts, folders: folders).process(id, with: model) }
    try await until("the answer waits") { await parts.filer.numberWaiting == 1 }

    switch meanwhile {
    case .nothing, .correction: break
    case .settingOff: isOn.withLock { $0 = false }
    case .leftInInbox:
        var document = try #require(try store.document(id))
        document.state = .leftInInbox
        try store.save(document)
    case .edited:
        // It still waits for the app, but it is not the one that was read anymore.
        var document = try #require(try store.document(id))
        document.metadata = earlier.metadata
        try store.save(document)
    case .folderRemoved:
        var folder = library.a
        folder.isActive = false
        try store.save(folder)
    case .subfolders:
        var folder = library.a
        folder.subfolderPerYear = true
        try store.save(folder)
    case .filedByUser:
        Task { _ = try? await parts.filer.move(id, to: b, subfolder: nil, name: "mine.pdf", kind: .filing, trigger: .user) }
        try await until("the user waits") { await parts.filer.numberWaiting == 2 }
    }
    gate.continuation.finish()
    let outcome = try await work.value
    try await until("the user has his turn") {
        let (waiting, running) = await (parts.filer.numberWaiting, parts.filer.runningMove)
        return waiting == 0 && running == nil
    }

    let document = try #require(try store.document(id)), triggers = try store.journal(for: id).map(\.trigger)
    switch meanwhile {
    case .nothing:
        #expect(outcome == .filed && triggers == [.automatic])
    case .settingOff:
        #expect(outcome == .review && document.reasons == [.needsConfirmation])
    case .correction:
        #expect(outcome == .review && document.state == .review && document.reasons != [])
    case .leftInInbox:
        #expect(outcome == .changed && document.state == .leftInInbox)
    case .edited:
        #expect(outcome == .changed && document.metadata == earlier.metadata)
    case .folderRemoved:
        #expect(outcome == .changed && document.state == .pending)
    case .subfolders:
        #expect(outcome == .review && document.reasons == [.yearMissing])
    case .filedByUser:
        try await until("the user has filed it") { try store.document(id)?.state == .filed }
        #expect(try store.document(id)?.location == .folder(b, path: "mine.pdf"))
    }
    if meanwhile != .nothing { #expect(try !store.journal(for: id).contains { $0.trigger == .automatic }) }
}

enum LastMoment: CaseIterable { case settingOff, leftInInbox, subfolders, edited }

/// Between saving what was read and the move: before the document is looked up, or while its file is
/// compared for the last time.
@Test(arguments: LastMoment.allCases)
func decidesAfterTheLastComparison(_ moment: LastMoment) async throws {
    let library = try TestLibrary(), isOn = Mutex(true), id = Mutex<DocumentID?>(nil), store = library.store
    try await library.confirmLetters(2)
    let files = HookedFiles(library.files, after: { call in
        // What was read is saved by now.
        guard call.name == (moment == .edited ? .entry : .sha256), let id = id.withLock({ $0 }), try store.latestSuggestion(for: id) != nil else { return }
        switch moment {
        case .settingOff: isOn.withLock { $0 = false }
        case .leftInInbox:
            var document = try #require(try store.document(id))
            document.state = .leftInInbox
            try store.save(document)
        case .subfolders:
            var folder = library.a
            folder.subfolderPerYear = true
            try store.save(folder)
        case .edited:
            var document = try #require(try store.document(id))
            document.metadata?.title = "Other title"
            try store.save(document)
        }
    })
    let new = try await library.addDocument(content: letter(), state: .pending)
    id.withLock { $0 = new }
    let parts = library.parts(files: files, alone: { isOn.withLock { $0 } })
    let folders = FolderService(files: files, store: store, roots: parts.roots, filer: parts.filer)
    let outcome = try await DocumentProcessor(parts, folders: folders).process(new, with: parts.classifier)
    #expect(outcome == (moment == .settingOff ? .review : .changed))
    let expected: [LastMoment: DocumentState] = [.settingOff: .review, .leftInInbox: .leftInInbox, .subfolders: .pending, .edited: .pending]
    #expect(try store.document(new)?.state == expected[moment])
    #expect(try store.journal(for: new).isEmpty)
}

/// The folder was renamed in Finder a moment ago. Looking for it takes time as well.
@Test func decidesAgainAfterItHasLookedForTheFolder() async throws {
    let library = try TestLibrary(), isOn = Mutex(true), hasAnswered = Mutex(false), root = library.url
    try await library.confirmLetters(2)
    _ = try await library.folderService().refresh()
    try library.moveByHand("A", to: "New")
    let files = HookedFiles(library.files, before: { call in
        if [.list, .names].contains(call.name), call.url.path() == root.path(), hasAnswered.withLock({ $0 }) { isOn.withLock { $0 = false } }
    })
    let id = try await library.addDocument(content: letter(), state: .pending)
    let model = ModelStub { _ in hasAnswered.withLock { $0 = true }; return letterAnswer() }
    let parts = library.parts(files: files, model: model, alone: { isOn.withLock { $0 } })
    let folders = FolderService(files: files, store: library.store, roots: parts.roots, filer: parts.filer)
    #expect(try await DocumentProcessor(parts, folders: folders).process(id, with: model) == .review)
    #expect(!isOn.withLock { $0 })
    #expect(try library.store.document(id)?.reasons == [.needsConfirmation] && library.store.journal(for: id).isEmpty)
}

/// Whether the app or the user renames it, the document goes where the folder is now.
@Test(arguments: [false, true])
func filesIntoAFolderThatWasRenamedDuringTheAnswer(byTheApp: Bool) async throws {
    let library = try TestLibrary(), a = library.a.id, filer = Mutex<Filer?>(nil)
    try await library.confirmLetters(2)
    _ = try await library.folderService().refresh()
    let model = ModelStub { _ in
        if byTheApp { _ = try await filer.withLock { $0! }.renameFolder(a, to: "New") } else { try library.moveByHand("A", to: "New") }
        return letterAnswer()
    }
    let id = try await library.addDocument(content: letter(), state: .pending), parts = library.parts(model: model)
    filer.withLock { $0 = parts.filer }
    let folders = FolderService(files: parts.files, store: library.store, roots: parts.roots, filer: parts.filer)
    #expect(try await DocumentProcessor(parts, folders: folders).process(id, with: model) == .filed)
    #expect(try library.store.document(id)?.location == .folder(a, path: letterName))
    #expect(library.paths().contains("New/\(letterName)") && model.requests.count == 1)
}

/// With the real file system, and the user is as fast as the model.
@Test func aCorrectionAtTheSameMomentCounts() async throws {
    for round in 0..<25 {
        let library = try TestLibrary(), store = library.store, b = library.b.id
        try await library.confirmLetters(3)
        let earlier = try store.documents(in: [.filed])[0], filer = Mutex<Filer?>(nil), isDone = Mutex(false)
        let model = ModelStub { _ in
            let filer = filer.withLock { $0! }
            try store.save(decision(earlier, b))
            Task {
                _ = try? await filer.move(earlier.id, to: b, subfolder: nil, name: "c.pdf", kind: .correction, trigger: .user)
                isDone.withLock { $0 = true }
            }
            try await Task.sleep(for: .milliseconds(round % 5))
            return letterAnswer()
        }
        let parts = library.parts(files: CoordinatedFileStore(), model: model)
        filer.withLock { $0 = parts.filer }
        let id = try await library.addDocument(content: letter(), state: .pending)
        let folders = FolderService(files: parts.files, store: store, roots: parts.roots, filer: parts.filer)
        let outcome = try await DocumentProcessor(parts, folders: folders).process(id, with: model)
        try await until("the correction is done") { isDone.withLock { $0 } }
        #expect(outcome == .review, "round \(round)")
    }
}

/// Whatever the caller has checked before.
@Test(arguments: [
    (DocumentState.review, true), (.leftInInbox, true), (.waitingForICloud, true), (.missing, true), (.filed, false), (.pending, false),
])
func filerMovesOnlyPendingDocumentsAlone(state: DocumentState, isInInbox: Bool) async throws {
    let library = try TestLibrary(), before = library.checksums().count
    let location: Location = isInInbox ? .inbox(name: "a.pdf") : .folder(library.a.id, path: "a.pdf")
    let id = try await library.addDocument(at: location, state: state), document = try library.store.document(id)
    await #expect(throws: FilingError.contentChanged) {
        try await library.services().filer.move(id, to: library.b.id, subfolder: nil, name: "b.pdf", kind: .filing, trigger: .automatic)
    }
    #expect(try library.store.document(id) == document && library.store.journal(for: id).isEmpty)
    #expect(library.checksums().count == before + 1)
}

@Test func filerLooksAtTheDocumentAgainAfterReadingTheFile() async throws {
    let library = try TestLibrary(), id = try await library.addDocument(state: .pending), store = library.store
    let files = HookedFiles(library.files, after: { call in
        guard call.name == .sha256 else { return }
        var document = try #require(try store.document(id))
        document.state = .leftInInbox
        try store.save(document)
    })
    await #expect(throws: FilingError.contentChanged) {
        try await library.services(files: files).filer
            .move(id, to: library.b.id, subfolder: nil, name: "b.pdf", kind: .filing, trigger: .automatic)
    }
    #expect(try store.document(id)?.state == .leftInInbox && store.journal(for: id).isEmpty)
}

/// The user is faster than the app. The text is still right, and without it nobody would ever find the
/// document by its content.
@Test(arguments: Work.allCases, [false, true])
func keepsTheTextOfADocumentThatTheUserFiledMeanwhile(during work: Work, isEdited: Bool) async throws {
    let library = try TestLibrary(), store = library.store, filer = Mutex<Filer?>(nil)
    let file = library.inbox.appending(path: "Scan 1.pdf")
    @Sendable func decide(_ now: Work) async throws {
        guard now == work else { return }
        let id = try #require(try store.documents(in: [.pending]).first).id
        // Another document than the one that was read.
        if isEdited { try Data(letter(9).utf8).write(to: file) }
        _ = try await filer.withLock { $0! }.move(
            id, to: library.b.id, subfolder: nil, name: "mine.pdf", kind: .filing, trigger: .user)
    }
    let recognizer = PlainTextRecognizer(after: { try await decide(.text) }), model = ModelStub { _ in
        try await decide(.model)
        return letterAnswer()
    }
    let time = TestTime(), parts = library.parts(recognizer: recognizer, model: model, time: time)
    filer.withLock { $0 = parts.filer }
    let engine = EngineScene(library, parts, time)
    try library.addFile("_Inbox/Scan 1.pdf", letter())
    try await engine.start()
    try await engine.advance(by: 5)
    let document = try engine.document("Scan 1.pdf")
    #expect(document.state == .filed && document.location == .folder(library.b.id, path: "mine.pdf"))
    #expect(try store.text(of: document.id).map(\.text) == (isEdited ? [] : [letter()]))
    #expect(try document.metadata == nil && store.latestSuggestion(for: document.id) == nil)
    #expect(try store.journal(for: document.id).map(\.trigger) == [.user])
    #expect(model.requests.count == (work == .text ? 0 : 1))
}
