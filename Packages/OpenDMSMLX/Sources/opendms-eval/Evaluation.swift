import Foundation
import OpenDMSCore
import OpenDMSPlatform

/// What counts as right for a document.
struct ExpectedFiling {
    /// Empty if no folder fits.
    let folders: [String]
    /// Whole names. Empty if the document has none. `nil` if nobody noted what is right: then it
    /// can never count as wrong. The same for the others.
    var senders: [String]?
    var dates: [CalendarDate]?
    /// For a folder with one subfolder per year.
    var years: [Int]?
}

/// A file to measure with.
struct EvaluationItem {
    let name: String
    /// What makes the document hard, if that is known.
    let kind: String
    let file: URL
    let expectation: ExpectedFiling
}

/// What openDMS would have done with one document, compared with what is right.
struct DocumentResult {
    enum Verdict: String { case filedRight = "filed and right", filedWrong = "filed and WRONG", review, failed }
    enum Field: String, CaseIterable { case folder, sender, date, year }

    let name, kind: String
    let expectation: ExpectedFiling
    let outcome: Result<Analysis, any Error>
    /// How often something was tried again after an error.
    let repeats: Int
    /// The sender is right apart from lost or additional dots and accents.
    let senderIsMisspelled: Bool
    /// The app has to ask, because the document lacks something that it needs.
    let mustBeReviewed: Bool
    /// Fields of the suggestion that are not right, noticed by a check or not. Empty without a suggestion.
    let wrong: [Field]

    /// - Parameter folders: The configured folders.
    init(
        name: String, kind: String, expectation: ExpectedFiling, outcome: Result<Analysis, any Error>, repeats: Int,
        folders: [Folder]
    ) {
        self.name = name
        self.kind = kind
        self.expectation = expectation
        self.outcome = outcome
        self.repeats = repeats
        let suggestion = try? outcome.get().suggestion
        wrong = suggestion.map { Self.wrong(in: $0, expectation, folders) } ?? []
        senderIsMisspelled = !wrong.contains(.sender) && suggestion?.metadata.sender.map { sender in
            expectation.senders?.contains { SenderSpelling.isSame(sender, $0) && SenderSpelling.isExact(sender, $0) } == false
        } == true
        let needsYear = folders.contains { $0.path == suggestion?.folderName && $0.subfolderPerYear }
        mustBeReviewed = expectation.folders.isEmpty || expectation.senders?.isEmpty == true
            || expectation.dates?.isEmpty == true || needsYear && expectation.years?.isEmpty == true
    }

    var analysis: Analysis? { try? outcome.get() }

    /// What happens with the complete rule for automatic filing, after the decisions that the
    /// simulated user has made so far.
    var automaticVerdict: Verdict {
        guard let analysis else { return .failed }
        if !analysis.reasonsToAsk(automaticFiling: true).isEmpty { return .review }
        return wrong.isEmpty ? .filedRight : .filedWrong
    }

    /// What would happen if the checks alone decided.
    var verdict: Verdict {
        guard let analysis else { return .failed }
        if !analysis.reasons.isEmpty { return .review }
        return wrong.isEmpty ? .filedRight : .filedWrong
    }

    /// Whether the model gave an answer and this part of it is right.
    func isRight(_ field: Field) -> Bool { analysis?.suggestion != nil && !wrong.contains(field) }

    private static func wrong(in suggestion: Suggestion, _ expected: ExpectedFiling, _ folders: [Folder]) -> [Field] {
        let metadata = suggestion.metadata
        /// No value is right if none is expected.
        func isRight<Value, Accepted>(_ value: Value?, _ accepted: [Accepted]?, _ matches: (Value, Accepted) -> Bool) -> Bool {
            guard let accepted else { return true }
            guard let value else { return accepted.isEmpty }
            return accepted.contains { matches(value, $0) }
        }
        let folderIsRight = isRight(suggestion.folderName, expected.folders, ==)
        let needsYear = folders.contains { $0.path == suggestion.folderName && $0.subfolderPerYear }
        return Field.allCases.filter { field in
            switch field {
            case .folder: !folderIsRight
            case .sender: !isRight(metadata.sender, expected.senders, SenderSpelling.isSame)
            case .date: !isRight(metadata.date, expected.dates, ==)
            // In a wrong folder, the year says nothing.
            case .year: folderIsRight && needsYear && !isRight(metadata.referenceYear, expected.years, ==)
            }
        }
    }
}

/// Compares a sender with the right name more strictly than the checks of the app do: a misread
/// letter, a missing word and an added address would all be in the name of the file.
enum SenderSpelling {
    /// Apart from case, punctuation, white space, legal forms, and dots and accents.
    static func isSame(_ a: String, _ b: String) -> Bool { letters(a) == letters(b) }

    /// Whether both have the same dots and accents.
    static func isExact(_ a: String, _ b: String) -> Bool { special(a) == special(b) }

    private static func letters(_ name: String) -> String { SenderMatcher.normalize(name).filter { $0 != " " } }

    private static func special(_ name: String) -> [Character] {
        name.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter && !$0.isASCII }
    }
}

/// Decides about every document that the app asks about, and never makes a mistake.
struct SimulatedUser {
    struct Decision {
        let metadata: DocumentMetadata
        let folder: Folder
    }

    private(set) var decisions: [Decision] = []

    /// A document that was filed alone counts as nothing, even if it was filed wrong: nobody
    /// noticed. One that fits nowhere stays where it is. Without a suggestion, the user files the
    /// document by hand, and nobody names a type.
    mutating func decide(_ result: DocumentResult, folders: [Folder]) {
        guard result.automaticVerdict == .review else { return }
        let suggestion = result.analysis?.suggestion
        let suggested = suggestion?.folderName.flatMap { result.isRight(.folder) ? $0 : nil }
        guard let path = suggested ?? result.expectation.folders.first,
              let folder = folders.first(where: { $0.path == path }) else { return }
        let old = suggestion?.metadata
        let metadata = DocumentMetadata(
            documentType: old?.documentType ?? "",
            sender: result.isRight(.sender) ? old?.sender : result.expectation.senders?.first,
            date: old?.date, referenceYear: old?.referenceYear, title: old?.title ?? "", tags: old?.tags ?? [])
        decisions.append(Decision(metadata: metadata, folder: folder))
    }

    func folders(sender: String, type: String) -> EarlierFilings {
        let wanted = DocumentMetadata(
            documentType: type, sender: sender, date: nil, referenceYear: nil, title: "", tags: [])
        func folders(_ matches: (DocumentMetadata, DocumentMetadata) -> Bool) -> [FolderID] {
            decisions.filter { matches($0.metadata, wanted) }.map(\.folder.id)
        }
        return EarlierFilings(
            confirming: folders(AutomaticFiling.isSameKind), possible: folders(AutomaticFiling.isPossiblySameKind))
    }

    /// The latest decisions about a sender that the text names. The app will also look for similar
    /// texts, which is not simulated.
    func examples(for text: String) -> [FilingExample] {
        decisions.compactMap { decision in
            guard let sender = decision.metadata.sender, SenderMatcher.occurs(sender, in: text) else { return nil }
            return FilingExample(
                sender: sender, documentType: decision.metadata.documentType, title: decision.metadata.title,
                folder: decision.folder.path)
        }.suffix(3)
    }
}

/// Runs the same code as the app over files and compares the results.
struct Evaluation {
    let folders: [Folder]
    let today: CalendarDate
    /// Whether the model sees earlier decisions about the same sender, as it will in the app. Only
    /// for series, because elsewhere the order of the documents would change the answers.
    var givesExamples = false

    /// Reads the files and never changes them.
    func measure(
        _ items: [EvaluationItem], as name: String, with classifier: any DocumentClassifier, details: DetailsFile?
    ) async throws -> Report.Row {
        let recognizer = VisionTextRecognizer()
        let analyzer = DocumentAnalyzer(
            recognizer: recognizer, classifier: classifier, checker: DocumentChecker())
        var user = SimulatedUser()
        var results: [DocumentResult] = []
        var memory = 0
        for item in items {
            let context = AnalysisContext(today: today, duplicateOf: nil, hasConflict: false) { [user] in
                user.folders(sender: $0, type: $1)
            }
            let outcome: Result<Analysis, any Error>
            var repeats = 0
            do {
                var examples: [FilingExample] = []
                if givesExamples {
                    // Read once more by the analyzer, so that its time stays comparable.
                    examples = user.examples(for: try await Self.repeating(count: &repeats) { try await recognizer.recognize(item.file) }
                        .map(\.text).joined(separator: "\n"))
                }
                outcome = .success(try await Self.repeating(count: &repeats) {
                    try await analyzer.analyze(item.file, folders: folders, examples: examples, context: context)
                })
            } catch {
                outcome = .failure(error)
            }
            let result = DocumentResult(
                name: item.name, kind: item.kind, expectation: item.expectation, outcome: outcome, repeats: repeats,
                folders: folders)
            results.append(result)
            user.decide(result, folders: folders)
            memory = max(memory, Machine.memoryFootprint)
            try details?.append(Report.detailsLine(of: result, in: name))
        }
        return Report.Row(name: name, results: results, memory: memory)
    }

    /// Tries up to three times. Vision fails now and then while another process keeps the GPU
    /// busy, which says nothing about the document. Never repeats because of an answer.
    ///
    /// - Parameter count: Gets one more for every repeat.
    static func repeating<Value>(
        pause: Duration = .seconds(5), count: inout Int, _ work: () async throws -> Value
    ) async throws -> Value {
        for _ in 1..<3 {
            do { return try await work() } catch { try await Task.sleep(for: pause) }
            count += 1
        }
        return try await work()
    }
}
