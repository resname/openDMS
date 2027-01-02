import Foundation
import OpenDMSCore
import OpenDMSSamples

/// The folders of a new library.
enum StarterFolders {
    enum Language: String { case german, english }

    /// The folders that the letters were written for.
    static var all: [Folder] { all(.german) }

    static func all(_ language: Language) -> [Folder] {
        switch language {
        case .german: SampleDocuments.starterFolders
        case .english: StarterSet.folders(.english).map {
            Folder(id: FolderID(), path: $0.name, fileID: nil, details: $0.details, subfolderPerYear: $0.subfolderPerYear, isActive: true)
        }
        }
    }

    /// The invented documents name the German folders.
    static let english = [
        "Arbeit": "Work", "Auto": "Car", "Bank & Finanzen": "Bank & Finance", "Behörden": "Authorities", "Gesundheit": "Health",
        "Rechnungen & Garantien": "Receipts & Warranties", "Steuern": "Taxes", "Versicherungen": "Insurance", "Wohnen": "Home",
    ]
}

/// Measures with the invented documents, drawn as scans of different quality.
///
/// The output is the same for both parts and shows no content, so that whoever tunes can see
/// the counts of the report part without learning from its documents.
struct InventedCommand {
    let options: Options

    func run() async throws {
        let part = try options.part()
        let set = try EvaluationSet.load(part), language = try options.folderLanguage()
        let folder = try TemporaryFolder()
        defer { folder.delete() }
        let sets = try options.qualities().map { quality in
            (name: quality.rawValue, items: try set.documents.map { try item(for: $0, quality, language, in: folder) })
        }
        print("""
            \(set.documents.count) invented documents, part \(part.rawValue), \
            \(set.documents.count { $0.acceptedFolders.isEmpty }) fit nowhere
            """)
        if language != .german { print("Folders: the \(language.rawValue) starter set") }
        try await measure(
            sets, options: options,
            evaluation: Evaluation(folders: StarterFolders.all(language), today: set.today, givesExamples: part.isSeries),
            knowsAllFields: true, reminder: part.isForTuning
                ? "It shows what the invented documents contain."
                : "It shows what the documents of the report part contain. Whoever tunes must not read it.")
    }

    /// One page as a photo, several as a PDF of scanned pages without text.
    private func item(
        for document: EvaluationDocument, _ quality: ScanQuality, _ language: StarterFolders.Language, in folder: TemporaryFolder
    ) throws -> EvaluationItem {
        let renderer = SampleRenderer()
        let isPhoto = document.pages.count == 1
        let content = isPhoto
            ? try renderer.jpeg(document.pages[0], quality: quality.rendering, exifOrientation: 1)
            : try renderer.pdf(document.pages, quality: quality.rendering, textLayer: nil)
        return EvaluationItem(
            name: document.id, kind: document.kind.rawValue,
            // The app never sees the name, so it may say what is inside.
            file: try folder.add(content, name: "\(document.id)-\(quality.rawValue).\(isPhoto ? "jpg" : "pdf")"),
            expectation: ExpectedFiling(document, language))
    }
}

extension ExpectedFiling {
    init(_ document: EvaluationDocument, _ language: StarterFolders.Language = .german) {
        // A test makes sure that none is missing.
        let folders = document.acceptedFolders.map { language == .german ? $0 : StarterFolders.english[$0] ?? $0 }
        self.init(
            folders: folders, senders: document.acceptedSenders, dates: document.acceptedDates,
            years: document.acceptedYears)
    }
}

enum ScanQuality: String, CaseIterable {
    case clean, photo, worn, poor

    var rendering: SampleRenderer.Quality {
        switch self {
        case .clean: .clean
        case .photo: .photo
        case .worn: .worn
        case .poor: .poor
        }
    }
}
