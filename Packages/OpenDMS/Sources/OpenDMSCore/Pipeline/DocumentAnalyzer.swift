import Foundation

/// What openDMS found out about a document.
public struct Analysis: Sendable {
    /// Empty if the file could not be read.
    public let pages: [PageText]
    /// `nil` if no model was asked or gave a usable answer.
    public let suggestion: Suggestion?
    /// Everything that speaks against filing the document. Empty: it is safe to file.
    public let reasons: [ReviewReason]
    /// How often the model was asked: 0, 1 or 2 times.
    public let attempts: Int
    public let duration: Duration

    public init(pages: [PageText], suggestion: Suggestion?, reasons: [ReviewReason], attempts: Int, duration: Duration) {
        self.pages = pages
        self.suggestion = suggestion
        self.reasons = reasons
        self.attempts = attempts
        self.duration = duration
    }
}

/// What is known about a file apart from its content.
public struct AnalysisContext: Sendable {
    public let today: CalendarDate
    public let duplicateOf: DocumentID?
    public let hasConflict: Bool
    /// Where the user filed earlier documents of a sender and type, one entry per document.
    public let sameSenderAndType: @Sendable (_ sender: String, _ type: String) -> [FolderID]

    public init(
        today: CalendarDate, duplicateOf: DocumentID?, hasConflict: Bool,
        sameSenderAndType: @escaping @Sendable (_ sender: String, _ type: String) -> [FolderID]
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

    public init(recognizer: any TextRecognizer, classifier: any DocumentClassifier, checker: DocumentChecker) {
        self.recognizer = recognizer
        self.classifier = classifier
        self.checker = checker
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
        func analysis(_ pages: [PageText], _ suggestion: Suggestion?, _ reasons: [ReviewReason]) -> Analysis {
            Analysis(
                pages: pages, suggestion: suggestion, reasons: reasons, attempts: attempts,
                duration: ContinuousClock.now - start)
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
        let reasons = checker.reasons(for: CheckInput(
            suggestion: suggestion, folder: active.first { $0.path == suggestion.folderName }, text: text,
            today: context.today,
            sameSenderAndType: metadata.sender.map { context.sameSenderAndType($0, metadata.documentType) } ?? [],
            duplicateOf: context.duplicateOf, hasConflict: context.hasConflict))
        return analysis(pages, suggestion, reasons)
    }

    /// Asks a second time after an unusable answer, in other words, or with half the text if it
    /// was too long.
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
        attempts = 1
        do {
            return try await ask(instructions, excerpt)
        } catch ClassifierError.invalidAnswer {
            attempts = 2
            return try await ask(instructions + PromptBuilder.secondTry, excerpt)
        } catch ClassifierError.contextTooLong {
            attempts = 2
            return try await ask(instructions, Excerpt.make(from: pages, maxCharacters: excerpt.count / 2))
        }
    }
}
