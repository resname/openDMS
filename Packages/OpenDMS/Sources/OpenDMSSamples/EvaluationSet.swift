import Foundation
import OpenDMSCore

/// An invented document that is harder to file than the samples, and what counts as right.
public struct EvaluationDocument: Equatable, Sendable {
    /// What makes the document hard.
    public enum Kind: String, CaseIterable, Decodable, Sendable {
        case severalDatesOrCompanies, table, taxOrPension, note, contract, receipt
        /// Looks like something else, for example advertising that looks like an invoice.
        case misleading
        /// The sender or the date is missing.
        case incomplete
        case english
        /// Readable, but not a matter of any folder.
        case noFolder
        /// In a series: one of the letters that a sender usually sends.
        case usual
        /// In a series: a letter that belongs elsewhere than the others.
        case exception
    }

    public let id: String
    public let kind: Kind
    /// Empty if no folder fits.
    public let acceptedFolders: [String]
    /// Whole names, as a careful person would write them in the name of the file, with sensible
    /// variants. Empty if the document names none.
    public let acceptedSenders: [String]
    /// Empty if the document has no date of issue.
    public let acceptedDates: [CalendarDate]
    /// For a folder with one subfolder per year. Empty if the document is about no year.
    public let acceptedYears: [Int]
    /// The text of each page.
    public let pages: [String]
}

/// The invented documents that openDMS is measured with, in two parts of similar make-up, each with
/// series of letters.
public struct EvaluationSet: Sendable {
    public enum Part: String, CaseIterable, Sendable {
        /// For finding out what goes wrong while prompt, descriptions or thresholds change.
        case tuning
        /// Run once at the end. Whoever tunes must not read it.
        case report
        /// Several letters of each sender, in their order, to measure the rule for automatic filing.
        case tuningSeries = "tuning-series"
        case reportSeries = "report-series"

        public var isSeries: Bool { self == .tuningSeries || self == .reportSeries }
        /// Whether whoever tunes may read it.
        public var isForTuning: Bool { self == .tuning || self == .tuningSeries }
        fileprivate var url: URL? { Bundle.module.url(forResource: "evaluation-\(rawValue)", withExtension: "json") }
        public var exists: Bool { url != nil }
    }

    public enum LoadingError: Error { case missing(Part) }

    /// The day on which the documents are filed, so that every run has the same result.
    public let today: CalendarDate
    public let documents: [EvaluationDocument]

    public static func load(_ part: Part) throws -> EvaluationSet {
        guard let url = part.url else { throw LoadingError.missing(part) }
        return try decode(Data(contentsOf: url))
    }

    static func decode(_ data: Data) throws -> EvaluationSet {
        struct File: Decodable {
            struct Document: Decodable {
                let id: String
                let kind: EvaluationDocument.Kind
                let acceptedFolders, acceptedSenders: [String]
                let acceptedDates: [CalendarDate]
                let acceptedYears: [Int]?
                /// The date is written so that a person can read it, but `DateNotations` cannot.
                let unusualDate: Bool?
                let pages: [[String]]
            }
            let today: CalendarDate
            let documents: [Document]
        }

        let file = try JSONDecoder().decode(File.self, from: data)
        let documents = file.documents.map {
            EvaluationDocument(
                id: $0.id, kind: $0.kind, acceptedFolders: $0.acceptedFolders, acceptedSenders: $0.acceptedSenders,
                acceptedDates: $0.acceptedDates, acceptedYears: $0.acceptedYears ?? [],
                pages: $0.pages.map { $0.joined(separator: "\n") })
        }
        for (document, source) in zip(documents, file.documents) {
            if let mistake = mistake(
                in: document, namesYears: source.acceptedYears != nil, hasUnusualDate: source.unusualDate == true
            ) {
                throw malformed("\(document.id): \(mistake)")
            }
        }
        guard Set(documents.map(\.id)).count == documents.count else { throw malformed("Two documents have the same id") }
        return EvaluationSet(today: file.today, documents: documents)
    }

    /// A wrong expectation would count a right answer as wrong, so everything is checked that can be.
    private static func mistake(in document: EvaluationDocument, namesYears: Bool, hasUnusualDate: Bool) -> String? {
        let folders = SampleDocuments.starterFolders
        let text = document.pages.joined(separator: "\n")
        let hasYear = folders.contains { $0.subfolderPerYear && document.acceptedFolders.contains($0.path) }
        if !document.acceptedFolders.allSatisfy({ name in folders.contains { $0.path == name } }) { return "unknown folder" }
        switch document.kind {
        case .noFolder where !document.acceptedFolders.isEmpty: return "noFolder accepts no folder"
        case .noFolder, .misleading: break
        default: if document.acceptedFolders.isEmpty { return "only noFolder and misleading can fit nowhere" }
        }
        let words = Set(SenderMatcher.normalize(text).split(separator: " "))
        for sender in document.acceptedSenders {
            // Word by word, because town and office can be on different lines.
            let name = SenderMatcher.normalize(sender).split(separator: " ")
            if name.isEmpty || !words.isSuperset(of: name) { return "sender is not in the text: \(sender)" }
        }
        for date in document.acceptedDates where !hasUnusualDate && !DateNotations.occurs(date, in: text) {
            return "date is not in the text: \(date.iso)"
        }
        for year in document.acceptedYears where !YearFinder.occurs(year, in: text) {
            return "year is not in the text: \(year)"
        }
        if hasYear != namesYears { return "acceptedYears belongs to documents of a folder with years, and only to those" }
        if document.pages.isEmpty || document.pages.contains(where: { $0.allSatisfy(\.isWhitespace) }) { return "empty page" }
        return nil
    }

    private static func malformed(_ description: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: [], debugDescription: description))
    }
}

extension SampleDocuments {
    /// The folders as openDMS creates them. Only taxes have one subfolder per year.
    public static let starterFolders = folders.map {
        Folder(
            id: FolderID(), path: $0.name, fileID: nil, details: $0.details, subfolderPerYear: $0.name == "Steuern",
            isActive: true)
    }
}
