import Foundation
import OpenDMSCore
import OpenDMSPlatform

/// What counts as right for a document.
struct ExpectedFiling {
    /// Empty if no folder fits.
    let folders: [String]
    /// A sender is right if it contains one of these. Empty if the document has none. `nil` if
    /// nobody noted what is right: then it can never count as wrong. The same for the others.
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
    /// Fields of the suggestion that are not right, noticed by a check or not. Empty without a suggestion.
    let wrong: [Field]

    /// - Parameter folders: The configured folders.
    init(name: String, kind: String, expectation: ExpectedFiling, outcome: Result<Analysis, any Error>, folders: [Folder]) {
        self.name = name
        self.kind = kind
        self.expectation = expectation
        self.outcome = outcome
        let suggestion = try? outcome.get().suggestion
        wrong = suggestion.map { Self.wrong(in: $0, expectation, folders) } ?? []
    }

    var analysis: Analysis? { try? outcome.get() }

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
            // Stricter than the check, which accepts a misread letter: the name of the file would have it.
            case .sender: !isRight(metadata.sender, expected.senders) {
                $0.range(of: $1, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            case .date: !isRight(metadata.date, expected.dates, ==)
            // In a wrong folder, the year says nothing.
            case .year: folderIsRight && needsYear && !isRight(metadata.referenceYear, expected.years, ==)
            }
        }
    }
}

/// Runs the same code as the app over files and compares the results.
struct Evaluation {
    let folders: [Folder]
    let today: CalendarDate

    /// Reads the files and never changes them.
    func measure(
        _ items: [EvaluationItem], as name: String, with classifier: any DocumentClassifier, details: DetailsFile?
    ) async throws -> Report.Row {
        let analyzer = DocumentAnalyzer(
            recognizer: VisionTextRecognizer(), classifier: classifier, checker: DocumentChecker())
        // No document has a past here: nothing was filed before, and every file is new.
        let context = AnalysisContext(today: today, duplicateOf: nil, hasConflict: false) { _, _ in [] }
        var results: [DocumentResult] = []
        var memory = 0
        for item in items {
            let outcome: Result<Analysis, any Error>
            do {
                outcome = .success(try await analyzer.analyze(item.file, folders: folders, examples: [], context: context))
            } catch {
                outcome = .failure(error)
            }
            let result = DocumentResult(
                name: item.name, kind: item.kind, expectation: item.expectation, outcome: outcome, folders: folders)
            results.append(result)
            memory = max(memory, Machine.memoryFootprint)
            try details?.append(Report.detailsLine(of: result, in: name))
        }
        return Report.Row(name: name, results: results, memory: memory)
    }
}
