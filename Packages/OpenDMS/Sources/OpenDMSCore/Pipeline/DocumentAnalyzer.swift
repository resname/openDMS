import Foundation

/// What openDMS found out about a document.
public struct Analysis: Sendable {
    /// Empty if the file could not be read.
    public let pages: [PageText]
    /// `nil` if no model was asked or gave a usable answer.
    public let suggestion: Suggestion?
    /// What the checks found. Empty is not enough to file the document without the user, see
    /// `reasonsToAsk(automaticFiling:)`.
    public let reasons: [ReviewReason]
    /// The user has put documents of this sender and type into the suggested folder before.
    public let isConfirmedKind: Bool
    /// How often the model was asked, 0 to 3 times.
    public let attempts: Int
    public let duration: Duration

    public init(
        pages: [PageText], suggestion: Suggestion?, reasons: [ReviewReason], isConfirmedKind: Bool, attempts: Int,
        duration: Duration
    ) {
        self.pages = pages
        self.suggestion = suggestion
        self.reasons = reasons
        self.isConfirmedKind = isConfirmedKind
        self.attempts = attempts
        self.duration = duration
    }
}

/// What is known about a file apart from its content.
public struct AnalysisContext: Sendable {
    public let today: CalendarDate
    public let duplicateOf: DocumentID?
    public let hasConflict: Bool
    /// Where the user filed earlier documents of a sender and type.
    public let sameSenderAndType: @Sendable (_ sender: String, _ type: String) -> EarlierFilings

    public init(
        today: CalendarDate, duplicateOf: DocumentID?, hasConflict: Bool,
        sameSenderAndType: @escaping @Sendable (_ sender: String, _ type: String) -> EarlierFilings
    ) {
        self.today = today
        self.duplicateOf = duplicateOf
        self.hasConflict = hasConflict
        self.sameSenderAndType = sameSenderAndType
    }
}

/// Reads a document, asks the model where it belongs, and checks the answer against the text.
public struct DocumentAnalyzer: Sendable {
    private let recognizer: any TextRecognizer
    private let classifier: any DocumentClassifier
    private let checker: DocumentChecker
    private let check: @Sendable (CheckInput) async throws -> [ReviewReason]

    /// - Parameter check: Instead of `DocumentChecker.reasons`, for example with a time limit.
    public init(
        recognizer: any TextRecognizer, classifier: any DocumentClassifier, checker: DocumentChecker,
        check: (@Sendable (CheckInput) async throws -> [ReviewReason])? = nil
    ) {
        self.recognizer = recognizer
        self.classifier = classifier
        self.checker = checker
        self.check = check ?? { checker.reasons(for: $0) }
    }

    /// Never changes the file.
    ///
    /// - Parameter folders: The configured folders. Only active ones can be suggested.
    /// - Throws: Every error that says nothing about the document, such as a model that is not
    ///   available or a file that is only in iCloud. The document then waits.
    public func analyze(
        _ file: URL, folders: [Folder], examples: [FilingExample], context: AnalysisContext
    ) async throws -> Analysis {
        let start = ContinuousClock.now
        var attempts = 0
        func analysis(_ pages: [PageText], _ suggestion: Suggestion?, _ reasons: [ReviewReason], isConfirmedKind: Bool = false) -> Analysis {
            Analysis(
                pages: pages, suggestion: suggestion,
                reasons: reasons + (pages.allSatisfy(\.isComplete) ? [] : [.textIncomplete]), isConfirmedKind: isConfirmedKind,
                attempts: attempts, duration: ContinuousClock.now - start)
        }
        /// For a document without a suggestion. What is known about the file still counts.
        func review(_ pages: [PageText], _ reason: ReviewReason) -> Analysis {
            analysis(pages, nil, [reason]
                + (context.duplicateOf.map { [.duplicate(of: $0)] } ?? []) + (context.hasConflict ? [.iCloudConflict] : []))
        }

        let pages: [PageText]
        do {
            pages = try await recognizer.recognize(file)
        } catch TextRecognitionError.damaged {
            return review([], .damaged)
        } catch TextRecognitionError.passwordProtected {
            return review([], .passwordProtected)
        }
        let text = pages.map(\.text).joined(separator: "\n")
        if checker.hasTooLittleText(text) { return review(pages, .tooLittleText) }

        let active = folders.filter(\.isActive)
        let suggestion: Suggestion
        do {
            suggestion = try await suggest(for: pages, folders: active, examples: examples, attempts: &attempts)
        } catch ClassifierError.refused {
            return review(pages, .modelRefused)
        } catch ClassifierError.invalidAnswer {
            return review(pages, .invalidAnswer)
        } catch ClassifierError.contextTooLong {
            return review(pages, .textTooLong)
        }
        let metadata = suggestion.metadata
        let folder = active.first { $0.path == suggestion.folderName }
        let decisions = metadata.sender.map { context.sameSenderAndType($0, metadata.documentType) } ?? .none
        let reasons = try await check(CheckInput(
            suggestion: suggestion, folder: folder, text: text, today: context.today, sameSenderAndType: decisions,
            duplicateOf: context.duplicateOf, hasConflict: context.hasConflict))
        let isConfirmedKind = folder.map { AutomaticFiling.isConfirmed($0.id, by: decisions) } ?? false
        return analysis(pages, suggestion, reasons, isConfirmedKind: isConfirmedKind)
    }

    /// Asks a second time after an unusable answer, in other words. If the text is too long, asks
    /// with half of it.
    private func suggest(
        for pages: [PageText], folders: [Folder], examples: [FilingExample], attempts: inout Int
    ) async throws -> Suggestion {
        let names = folders.map(\.path)
        let instructions = PromptBuilder.instructions(
            folders: folders.map { FolderChoice(name: $0.path, details: $0.details) }, examples: examples)
        func ask(_ instructions: String, _ excerpt: String) async throws -> Suggestion {
            let request = ClassificationRequest(instructions: instructions, documentText: excerpt, folderNames: names)
            return try AnswerParser.parse(await classifier.classify(request), folderNames: names)
        }

        let excerpt = Excerpt.make(
            from: pages, maxCharacters: Excerpt.characterBudget(contextTokens: classifier.descriptor.contextTokens))
        func askWithLessTextIfNeeded(_ instructions: String) async throws -> Suggestion {
            attempts += 1
            do {
                return try await ask(instructions, excerpt)
            } catch ClassifierError.contextTooLong {
                attempts += 1
                return try await ask(instructions, Excerpt.make(from: pages, maxCharacters: excerpt.count / 2))
            }
        }
        do {
            return try await askWithLessTextIfNeeded(instructions)
        } catch ClassifierError.invalidAnswer where attempts == 1 {
            return try await askWithLessTextIfNeeded(instructions + PromptBuilder.secondTry)
        }
    }
}
