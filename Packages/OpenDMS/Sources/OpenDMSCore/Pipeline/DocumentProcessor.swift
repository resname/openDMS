import Foundation

/// Reads one document of the inbox, asks the model about it, and files it or hands it to the user.
///
/// Only a document in the state `pending` is processed, and it leaves this state only with a result
/// about exactly the content that is in the file at that moment.
public struct DocumentProcessor: Sendable {
    public enum Outcome: Equatable, Sendable {
        case filed, review
        /// The file, the document or its folder changed meanwhile, or is gone. Look again.
        case changed
        case onlyInICloud
        /// Also if the system says nothing about the file.
        case heldByOtherApp
        /// The document waits for the model. No text was sent.
        case modelProblem(ClassifierProblem)
        /// Try it again later. After the last attempt, the document goes to review instead.
        case failed(attempts: Int, error: String)
        /// The journal entry of its move is still open, and `Recovery` has to find out what happened.
        case moveUnfinished
    }

    /// Also if the work ended the app, because every attempt is counted before it begins.
    static let maximumAttempts = 3

    private let parts: EngineParts
    private let folders: FolderService
    private var store: any Store { parts.store }
    private var files: any FileStore { parts.files }

    init(_ parts: EngineParts, folders: FolderService) {
        self.parts = parts
        self.folders = folders
    }

    /// What the engine does in between.
    struct Hooks: Sendable {
        /// This attempt was counted.
        var hasBegun: @Sendable (_ attempt: Int) async -> Void = { _ in }
        var beforeText: @Sendable () async throws -> Void = {}
        /// After the text was read.
        var beforeModel: @Sendable () async throws -> Void = {}
        /// The work took too long, and nobody can end it. `rest` ends when it does.
        var neverEnds: @Sendable (_ work: Work, _ rest: Task<Void, Never>) async -> Void = { _, _ in }
    }

    enum Work: Sendable {
        case text, model, checks

        fileprivate var error: any Error {
            switch self {
            case .text: TextRecognitionError.failed
            case .model: ModelTookTooLong()
            case .checks: ChecksTookTooLong()
            }
        }
    }

    /// - Throws: `CancellationError`, `FileStoreError` if library or inbox is not there, and an error of
    ///   the store if it cannot be used. The document is then `pending` as before.
    func process(
        _ id: DocumentID, with classifier: any DocumentClassifier, hooks: Hooks = Hooks()
    ) async throws -> Outcome {
        guard let document = try store.document(id), document.state == .pending, document.location.isInInbox,
              let url = parts.roots.url(for: document.location, folders: [])
        else { return .changed }
        let attempt = try store.countAttempt(for: id)
        if attempt > Self.maximumAttempts { return try await review(document, [.processingInterrupted]) }
        await hooks.hasBegun(attempt)
        do {
            let outcome = try await work(on: document, at: url, classifier, hooks)
            switch outcome {
            case .filed, .review, .failed, .moveUnfinished: break
            case .changed, .onlyInICloud, .heldByOtherApp, .modelProblem: try store.setAttempts(attempt - 1, for: id)
            }
            return outcome
        } catch {
            return try await settle(error, document, at: url, attempt)
        }
    }

    // MARK: Reading and asking

    private func work(
        on document: Document, at url: URL, _ classifier: any DocumentClassifier, _ hooks: Hooks
    ) async throws -> Outcome {
        guard let file = try files.entry(at: url), file.fileID == document.fileID || document.reasons.contains(.fileReplaced)
        else { return .changed }
        guard file.isLocal else { return .onlyInICloud }
        // The user can choose another model at any time, and `ModelManager` stays the same then.
        let model = classifier.descriptor
        let classifier = Limited(base: classifier, processor: self, hooks: hooks)
        if case .unavailable(let problem) = try await classifier.availability() { return .modelProblem(problem) }

        let sha256 = try await files.sha256(of: url)
        try await hooks.beforeText()
        // All of it before the model, because both need gigabytes to work, and because the examples depend
        // on the text.
        let text = try await ReadText { try await recognizer(hooks).recognize(url) }
        try Task.checkCancellation()
        try await hooks.beforeModel()
        func discard() async throws -> Outcome {
            try await keepText(try? text.pages, of: sha256, for: document.id)
            return .changed
        }
        // The user was faster, so nobody needs an answer.
        guard try store.document(document.id) == document else { return try await discard() }
        let folders = try store.folders(), decisions = try earlierDecisions()
        let known = try knownDocument(like: sha256, than: document.id)
        let analysis = try await DocumentAnalyzer(
            recognizer: text, classifier: classifier, checker: DocumentChecker(), check: { try await check($0, hooks) }
        ).analyze(
            url, folders: folders, examples: try ExampleFinder(store: store).examples(sender: nil, text: text.whole),
            context: AnalysisContext(
                today: CalendarDate(parts.now()), duplicateOf: known, hasConflict: file.hasConflict,
                sameSenderAndType: decisions.folders))
        // All of that took time, and it is worth something only for this content.
        guard try files.entry(at: url) == file, try await files.sha256(of: url) == sha256, try files.entry(at: url) == file
        else { return try await discard() }
        // Otherwise nobody can say which one has answered.
        guard classifier.descriptor.id == model.id else { return .changed }

        var analyzed = document
        // With `fileReplaced`, it says that the user has not confirmed the file.
        if !document.reasons.contains(.fileReplaced) { analyzed.fileID = file.fileID }
        analyzed.size = file.size
        analyzed.sha256 = sha256
        analyzed.modified = file.modified
        analyzed.metadata = analysis.suggestion?.metadata
        let kept = document.reasons.filter(\.isForTheUserAlone)
        // The model has seen these paths. The user can rename a folder at any time, so from here on only
        // its ID counts.
        let folder = folders.first { $0.isActive && $0.path == analysis.suggestion?.folderName }?.id
        analyzed.reasons = kept + (kept.isEmpty ? try reasonsToAsk(analysis, by: model, analyzed, folder) : analysis.reasons)
        analyzed.state = analyzed.reasons.isEmpty ? .pending : .review
        guard try await save(analyzed, replacing: document, analysis, by: model) else { return try await discard() }
        guard analyzed.reasons.isEmpty, let folder else { return .review }
        return try await fileAlone(analyzed, analysis, by: model, into: folder)
    }

    // MARK: Time

    fileprivate static let timeForPage: TimeInterval = 2 * 60, mostForText: TimeInterval = 30 * 60
    fileprivate static let timeForAnswer: TimeInterval = 10 * 60
    private static let timeForChecks: TimeInterval = 60

    /// One that gives up after a while.
    func recognizer(_ hooks: Hooks) -> any TextRecognizer {
        LimitedRecognizer(base: parts.recognizer, processor: self, hooks: hooks)
    }

    /// Another attempt would take as long, so the user is asked at once, with the answer of the model.
    private func check(_ input: CheckInput, _ hooks: Hooks) async throws -> [ReviewReason] {
        do {
            return try await limited(Self.timeForChecks, .checks, hooks) { [check = parts.check] in
                let reasons = check(input)
                // Then they are not complete.
                try Task.checkCancellation()
                return reasons
            }
        } catch is ChecksTookTooLong {
            return [.checksIncomplete]
        }
    }

    /// One file must not keep the others waiting for ever.
    fileprivate func limited<Value: Sendable>(
        _ limit: TimeInterval, _ work: Work, _ hooks: Hooks, _ run: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        do {
            return try await TimeLimit(clock: parts.clock, uptime: parts.uptime).run(limit, run)
        } catch let error as TimeLimit.Exceeded {
            if let rest = error.rest { await hooks.neverEnds(work, rest) }
            try Task.checkCancellation()
            throw work.error
        }
    }

    // MARK: Deciding

    /// The setting, the decisions of the user and the other documents count as they are now.
    private func reasonsToAsk(
        _ analysis: Analysis, by model: ModelDescriptor, _ document: Document, _ folder: FolderID?
    ) throws -> [ReviewReason] {
        let decisions = try earlierDecisions()
        let reasons = analysis.reasonsToAsk(
            automaticFiling: parts.settings().mayFileAlone(confirmedDocuments: decisions.count, modelID: model.id))
        guard reasons.isEmpty else { return reasons }
        if let known = try knownDocument(like: document.sha256, than: document.id) { return [.duplicate(of: known)] }
        guard let folder, let metadata = document.metadata, let sender = metadata.sender,
              AutomaticFiling.isConfirmed(folder, by: decisions.folders(sender, metadata.documentType))
        else { return [.firstOfItsKind] }
        return []
    }

    /// The only place where the engine asks what the user has decided before.
    private func earlierDecisions() throws -> (count: Int, folders: @Sendable (_ sender: String, _ type: String) -> EarlierFilings) {
        let filings = try store.confirmedFilings()
        return (filings.count, { filings.folders(sender: $0, type: $1) })
    }

    /// A document with the same content, filed ones first. One that disappeared from the inbox before
    /// anybody filed it does not count.
    private func knownDocument(like sha256: String?, than id: DocumentID) throws -> DocumentID? {
        guard let sha256 else { return nil }
        let known = try store.documents(sha256: sha256).filter { $0.id != id && ($0.state != .missing || $0.filedAt != nil) }
        return (known.first { $0.state == .filed } ?? known.first)?.id
    }

    // MARK: Results

    /// The check whether the user has to be asked is repeated in the same step as the move. Between the
    /// answer of the model and the move, the app can wait for other moves, for the file and for the folder.
    private func fileAlone(
        _ document: Document, _ analysis: Analysis, by model: ModelDescriptor, into id: FolderID
    ) async throws -> Outcome {
        @Sendable func folder() throws -> Folder? { try store.folders().first { $0.id == id && $0.isActive } }
        let year = document.metadata?.referenceYear.map(String.init)
        @Sendable func move() async throws {
            try await parts.filer.exclusively {
                // The user can have removed it.
                guard let metadata = document.metadata, let current = try folder() else { throw FilingError.contentChanged }
                if current.subfolderPerYear, year == nil { throw HasToAsk(reasons: [.yearMissing]) }
                let target = try Filer.target(
                    in: id, subfolder: current.subfolderPerYear ? year : nil,
                    name: FileNamer.name(for: metadata, originalName: document.originalName))
                _ = try await parts.filer.perform(document.id, to: target, kind: .filing, trigger: .automatic, undoes: nil) {
                    guard try store.document(document.id) == document, try folder() == current
                    else { throw FilingError.contentChanged }
                    let reasons = try reasonsToAsk(analysis, by: model, document, id)
                    if !reasons.isEmpty { throw HasToAsk(reasons: reasons) }
                }
            }
        }
        do {
            do {
                try await move()
            } catch FilingError.folderMissing {
                // Perhaps it was only renamed in Finder a moment ago.
                _ = try await folders.refresh()
                try await move()
            }
            return .filed
        } catch let error as HasToAsk {
            return try await review(document, error.reasons)
        } catch let error as FilingError {
            if try store.plannedEntries().contains(where: { $0.documentID == document.id }) { return .moveUnfinished }
            // `Filer` has closed the entry and said why.
            if try store.document(document.id)?.state == .review { return .review }
            switch error {
            case .contentChanged, .sourceMissing: return .changed
            case .folderMissing(let id), .folderNotConfirmed(let id): return try await review(document, [.folderUnavailable(id)])
            case .unfinished: return try await review(document, [.otherMoveUnfinished])
            case .store(.notLocal):
                // `Filer` has asked for the download if the folder is the reason.
                let place = parts.roots.url(for: .folder(id, path: year ?? "-"), folders: try store.folders())
                if let place, try files.placeholder(onTheWayTo: place) != nil { throw FolderNotLoaded(id: id) }
                throw error
            default: throw error
            }
        }
    }

    /// - Parameter document: As it was when its processing began, or as it was saved since.
    private func review(_ document: Document, _ reasons: [ReviewReason]) async throws -> Outcome {
        var reviewed = document
        reviewed.state = .review
        reviewed.reasons = document.reasons.filter(\.isForTheUserAlone) + reasons
        return try await save(reviewed, replacing: document) ? .review : .changed
    }

    /// - Returns: False if somebody else has changed the document meanwhile. Then nothing is saved.
    private func save(
        _ document: Document, replacing old: Document, _ analysis: Analysis? = nil, by model: ModelDescriptor? = nil
    ) async throws -> Bool {
        // Otherwise a move that the user has started could be forgotten again.
        try await parts.filer.exclusively {
            guard try store.document(old.id) == old else { return false }
            if let analysis {
                try store.saveText(analysis.pages, for: document.id)
                if let model, analysis.attempts > 0 {
                    try store.save(StoredSuggestion(
                        documentID: document.id, suggestion: analysis.suggestion, modelID: model.id,
                        promptVersion: PromptBuilder.version, seconds: analysis.duration / .seconds(1), createdAt: parts.now()))
                }
            }
            try store.save(document)
            return true
        }
    }

    /// The user has settled the document while the app was busy with it. If it still has this content, the
    /// search needs its text. Everything else is as the user wants it.
    private func keepText(_ pages: [PageText]?, of sha256: String, for id: DocumentID) async throws {
        guard let pages else { return }
        try await parts.filer.exclusively {
            guard let current = try store.document(id), current.state != .pending, current.sha256 == sha256 else { return }
            try store.saveText(pages, for: id)
        }
    }

    // MARK: Errors

    /// Tells an error that is about the document from one that is about everything.
    private func settle(
        _ error: any Error, _ document: Document, at url: URL, _ attempt: Int
    ) async throws -> Outcome {
        func takeBack() throws { try store.setAttempts(attempt - 1, for: document.id) }
        // A cancelled access to a file looks like one that has to wait.
        if Task.isCancelled {
            try? takeBack()
            throw CancellationError()
        }
        var reason = ReviewReason.unexpectedError(String(describingWithoutContent: error))
        switch error {
        case let error as StoreError:
            guard case .refused = error else {
                try? takeBack()
                throw error
            }
        case ClassifierError.unavailable(.unreachable), is ModelTookTooLong:
            // It was there a moment ago. The document can be why it is not anymore.
            reason = .processingInterrupted
        case ClassifierError.unavailable(let problem):
            try takeBack()
            return .modelProblem(problem)
        case TextRecognitionError.failed:
            reason = .recognitionFailed
        case let error as FolderNotLoaded:
            reason = .folderUnavailable(error.id)
        default:
            guard let problem = Self.problem(of: error) else { break }
            do {
                try parts.roots.check(in: files)
            } catch {
                try takeBack()
                throw error
            }
            let file: FileEntry?
            do {
                file = try files.entry(at: url)
            } catch {
                // Library and inbox are there, so this is only about the file.
                try takeBack()
                return .heldByOtherApp
            }
            guard problem == .notLocal || file == nil else { break }
            try takeBack()
            guard let file else { return .changed }
            return file.isLocal ? .heldByOtherApp : .onlyInICloud
        }
        guard attempt >= Self.maximumAttempts else {
            return .failed(attempts: attempt, error: String(describingWithoutContent: error))
        }
        // What was saved since the work began is still right.
        guard let current = try store.document(document.id), current.state == .pending else { return .changed }
        return try await review(current, [reason])
    }

    /// `nil` if the error has nothing to do with files.
    private static func problem(of error: any Error) -> FileStoreError? {
        switch error {
        case let error as FileStoreError: error
        case FilingError.store(let error): error
        case TextRecognitionError.notLocal: .notLocal
        default: nil
        }
    }
}

private struct ModelTookTooLong: Error {}
private struct ChecksTookTooLong: Error {}

private struct LimitedRecognizer: TextRecognizer {
    let base: any TextRecognizer
    let processor: DocumentProcessor
    let hooks: DocumentProcessor.Hooks

    func recognize(_ file: URL) async throws -> [PageText] {
        let forPage = DocumentProcessor.timeForPage, most = DocumentProcessor.mostForText
        let pages = try await processor.limited(forPage, .text, hooks) { try? await base.pageCount(of: file) }
        let limit = pages.map { min(forPage * Double(max($0, 1)), most) } ?? most
        return try await processor.limited(limit, .text, hooks) { try await base.recognize(file) }
    }
}

/// A model whose every answer has a time limit.
private struct Limited: DocumentClassifier {
    let base: any DocumentClassifier
    let processor: DocumentProcessor
    let hooks: DocumentProcessor.Hooks
    var descriptor: ModelDescriptor { base.descriptor }

    func availability() async throws -> ClassifierAvailability {
        try await processor.limited(DocumentProcessor.timeForAnswer, .model, hooks) { try await base.availability() }
    }
    func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        try await processor.limited(DocumentProcessor.timeForAnswer, .model, hooks) { try await base.classify(request) }
    }
    func unload() async throws { try await base.unload() }
}

/// It would be filed alone, but at the last moment there is a reason to ask the user.
private struct HasToAsk: Error { let reasons: [ReviewReason] }

/// The folder, or one around it, is only in iCloud.
private struct FolderNotLoaded: Error { let id: FolderID }

/// The text of a document that was read already, or the reason why it could not be read.
private struct ReadText: TextRecognizer {
    private let result: Result<[PageText], any Error>
    var pages: [PageText] { get throws { try result.get() } }
    var whole: String { ((try? pages) ?? []).map(\.text).joined(separator: "\n") }

    /// Throws only what says nothing about the content.
    init(_ read: () async throws -> [PageText]) async throws {
        do {
            result = .success(try await read())
        } catch let error as TextRecognitionError where error == .damaged || error == .passwordProtected {
            result = .failure(error)
        }
    }

    func recognize(_ file: URL) async throws -> [PageText] { try pages }
}
