import Foundation
import OpenDMSCore

/// The result of an evaluation as text.
///
/// `text` is printed and may be passed on: it has counts, times and names of review reasons,
/// but nothing from a document, not even its file name. `details` has everything.
struct Report {
    /// One model, with one quality if there are several.
    struct Row {
        let name: String
        let results: [DocumentResult]
        /// The highest value after any document, in bytes.
        let memory: Int

        /// The name without the quality.
        fileprivate var model: Substring { name.prefix { $0 != " " } }
    }

    let rows: [Row]
    /// False if only the folder of each document is known. Then the order in which the documents
    /// came is not known either, and nothing can be said about automatic filing.
    let knowsAllFields: Bool

    var text: String {
        let checks = Self.table([
            "Model", "Documents", "Folder right", "To review", "Filed and right", "Filed and WRONG", "Refused", "Failed",
            "Repeats", "Median s", "Memory",
        ], rows.map(\.cells))
        let rule = Self.table(
            ["Model", "Asked", "Of these all right", "Filed alone and right", "Filed alone and WRONG", "Failed"], rows.map(\.ruleCells))
        let notes = rows.flatMap { $0.notes(knowsAllFields: knowsAllFields) }
        return (["If the checks alone decided:"] + checks
            + (knowsAllFields ? ["", "With the complete rule for automatic filing:"] + rule + differentWrong : [])
            + [""] + notes + ["", legend]).joined(separator: "\n")
    }

    /// One letter in two qualities is one mistake. Only if a model has several rows.
    private var differentWrong: [String] {
        let models = rows.map(\.model).reduce(into: [Substring]()) { if !$0.contains($1) { $0.append($1) } }
        guard models.count < rows.count else { return [] }
        let counts = models.map { model in
            let wrong = rows.filter { $0.model == model }.flatMap(\.results).filter { $0.automaticVerdict == .filedWrong }
            return "\(model) \(Set(wrong.map(\.name)).count)"
        }
        return ["Different documents filed alone and WRONG in any quality: \(counts.joined(separator: ", "))"]
    }

    private static func table(_ titles: [String], _ rows: [[String]]) -> [String] {
        let table = [titles] + rows
        let widths = titles.indices.map { column in table.map { $0[column].count }.max() ?? 0 }
        return table.map { cells in
            zip(cells, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ")
                .replacing(/\ +$/, with: "")
        }
    }

    private var legend: String {
        let wrong = knowsAllFields
            ? "wrong folder, sender, date or subfolder for the year, and no check noticed"
            : "wrong folder, and no check noticed. Nobody noted the right sender, date and year,\n"
                + "                 so mistakes in those are NOT counted here"
        let rule = knowsAllFields ? """
            The complete rule files alone only what the checks let through and what the user has put
            into the same folder twice before, with the same sender and type. Earlier decisions are
            simulated: somebody decides rightly about every document that the app asks about, one after
            the other. Only documents filed alone count as filed here.
            Of these all right   one click is enough, because every answer is right


            """ : ""
        return rule + """
            In the first table, every document is in exactly one of: To review, Filed and right, Filed and WRONG, Failed.
            Folder right     the model chose an expected folder, or none if none fits. A document
                 that the model gave no answer for does not count
            Filed and WRONG  \(wrong)
            Refused          part of To review
            Failed           no result, because the file could not be reached or the model could not run
            Repeats          how often a document was tried again after an error, up to twice for each
                             step. Vision can fail while the GPU is busy. Never because of an answer
            Titles           part of the file name, but nobody noted the right ones: no number here says
                             how often they are wrong. Listed are only those that repeat the sender or
                             are a single general word
            Median s         per document, with text recognition
            """
    }

    // MARK: Details

    static let detailsHeader = details(of: nil, in: "").map(\.title).joined(separator: "\t")

    /// One line with everything about a document, for the file that `--details` names.
    static func detailsLine(of result: DocumentResult, in run: String) -> String {
        details(of: result, in: run)
            .map { $0.value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.joined(separator: "\t")
    }

    private static func details(of result: DocumentResult?, in run: String) -> [(title: String, value: String)] {
        func either(_ values: [String]?) -> String { values.map { $0.isEmpty ? "none" : $0.joined(separator: " / ") } ?? "" }
        let expected = result?.expectation, analysis = result?.analysis
        let suggestion = analysis?.suggestion, metadata = suggestion?.metadata
        let reasons: [String] = analysis?.reasons.map(label) ?? []
        let wrong: [String] = result?.wrong.map(\.rawValue) ?? []
        let years: [String]? = expected?.years?.map { String($0) }
        let seconds = analysis.map { String(format: "%.1f", $0.duration / .seconds(1)) }
        var error = ""
        if case .failure(let failure) = result?.outcome { error = withoutHomeFolder("\(failure)") }

        var columns: [(title: String, value: String)] = []
        func add(_ title: String, _ value: String?) { columns.append((title, value ?? "")) }
        add("Run", run)
        add("Document", result?.name)
        add("Kind", result?.kind)
        add("Result", result?.verdict.rawValue)
        // Nobody noted more than the folder: see `knowsAllFields`.
        add("With the rule", expected?.senders == nil ? nil : result?.automaticVerdict.rawValue)
        add("Wrong", wrong.joined(separator: ", "))
        add("Reasons", reasons.joined(separator: ", "))
        add("Expected folder", either(expected?.folders))
        add("Folder", suggestion.map { $0.folderName ?? "none" })
        add("Expected sender", either(expected?.senders))
        add("Sender", metadata?.sender)
        add("Expected date", either(expected?.dates?.map(\.iso)))
        add("Date", metadata?.date?.iso)
        add("Expected year", either(years))
        add("Year", metadata?.referenceYear.map { String($0) })
        add("Type", metadata?.documentType)
        add("Title", metadata?.title)
        add("Suggested folder", suggestion?.suggestedFolder)
        add("Attempts", analysis.map { String($0.attempts) })
        add("Repeats", result.map { String($0.repeats) })
        add("Seconds", seconds)
        add("Error", error)
        return columns
    }

    /// Without the ID that some reasons carry.
    fileprivate static func label(_ reason: ReviewReason) -> String { String("\(reason)".prefix { $0 != "(" }) }

    /// Nothing but the kind of error, because a description can contain a path.
    fileprivate static func label(_ error: any Error) -> String {
        switch error {
        // Its only value is another plain case.
        case let error as ClassifierError: "\(error)"
        case is TextRecognitionError, is FileStoreError: String("\(error)".prefix { $0 != "(" })
        default: "\(type(of: error))"
        }
    }
}

extension Report.Row {
    private func count(_ verdict: DocumentResult.Verdict) -> Int { results.count { $0.verdict == verdict } }

    fileprivate var ruleCells: [String] {
        let asked = results.filter { $0.automaticVerdict == .review }
        let allRight = asked.count { $0.analysis?.suggestion != nil && $0.wrong.isEmpty && !$0.mustBeReviewed }
        return [
            name, "\(asked.count)", "\(allRight)", "\(results.count { $0.automaticVerdict == .filedRight })",
            "\(results.count { $0.automaticVerdict == .filedWrong })", "\(count(.failed))",
        ]
    }

    fileprivate var cells: [String] {
        let seconds = results.compactMap { $0.analysis.map { $0.duration / .seconds(1) } }.sorted()
        let median = seconds.isEmpty ? nil : (seconds[(seconds.count - 1) / 2] + seconds[seconds.count / 2]) / 2
        return [
            name, "\(results.count)", "\(results.count { $0.isRight(.folder) })", "\(count(.review))",
            "\(count(.filedRight))", "\(count(.filedWrong))",
            "\(results.count { $0.analysis?.reasons.contains(.modelRefused) == true })", "\(count(.failed))",
            "\(results.map(\.repeats).reduce(0, +))", median.map { String(format: "%.1f", $0) } ?? "-", String(format: "%.1f GB", Double(memory) / 1e9),
        ]
    }

    fileprivate func notes(knowsAllFields: Bool) -> [String] {
        func note(_ title: String, _ labels: [String]) -> String? {
            let counts = Dictionary(labels.map { ($0, 1) }, uniquingKeysWith: +)
            let list = counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { "\($0.key) \($0.value)" }
            return list.isEmpty ? nil : "\(title) (\(name)): \(list.joined(separator: ", "))"
        }
        let failures = results.compactMap { result -> String? in
            guard case .failure(let error) = result.outcome else { return nil }
            return Report.label(error)
        }
        let unnoticed = results.filter { $0.verdict == .filedWrong }.flatMap(\.wrong).map(\.rawValue)
        let inVain = results.count {
            $0.verdict == .review && $0.analysis?.suggestion != nil && $0.wrong.isEmpty && !$0.mustBeReviewed
        }
        let titles = results.compactMap { $0.analysis?.suggestion?.metadata }.flatMap(TitleProblem.all)
        let secondTries = results.count { ($0.analysis?.attempts ?? 0) > 1 }
        let answers = """
            Answers right (\(name)): sender \(results.count { $0.isRight(.sender) }), \
            of these misspelled \(results.count(where: \.senderIsMisspelled)), date \(results.count { $0.isRight(.date) }); in review although everything was right: \(inVain)
            """
        return [
            note("Filed and WRONG", unnoticed),
            !knowsAllFields ? nil : note("Filed alone and WRONG", results.filter { $0.automaticVerdict == .filedWrong }.flatMap(\.wrong).map(\.rawValue)),
            note("Review reasons", results.flatMap { $0.analysis?.reasons ?? [] }.map(Report.label)),
            note("Titles", titles.map(\.rawValue)), secondTries > 0 ? "Second tries (\(name)): \(secondTries)" : nil,
            note("Failed", failures), knowsAllFields ? answers : nil,
        ].compactMap(\.self)
    }
}

/// What is wrong with a title can only be seen without knowing the document if it is one of these.
enum TitleProblem: String {
    case repeatsSender = "repeats the sender", isGeneral = "only a general word"

    private static let generalWords: Set = [
        "rechnung", "quittung", "beleg", "kassenbon", "kassenbeleg", "bescheid", "bescheinigung", "brief", "schreiben",
        "mitteilung", "information", "dokument", "vertrag", "angebot", "notiz", "bestatigung", "einladung", "mahnung",
        "invoice", "receipt", "letter", "document", "contract", "notice", "confirmation",
    ]

    static func all(in metadata: DocumentMetadata) -> [TitleProblem] {
        var problems: [TitleProblem] = []
        if let sender = metadata.sender, SenderMatcher.occurs(sender, in: metadata.title) { problems.append(.repeatsSender) }
        if generalWords.contains(SenderMatcher.normalize(metadata.title)) { problems.append(.isGeneral) }
        return problems
    }
}
