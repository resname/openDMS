import Foundation
import OpenDMSCore
import OpenDMSSamples

/// The folders of a new library.
enum StarterFolders {
    static var all: [Folder] { SampleDocuments.starterFolders }
}

/// Measures with the invented documents, drawn as scans of different quality.
///
/// The output is the same for both parts and shows no content, so that whoever tunes can see
/// the counts of the report part without learning from its documents.
struct InventedCommand {
    let options: Options

    func run() async throws {
        let part = try options.part()
        let set = try EvaluationSet.load(part)
        let folder = try TemporaryFolder()
        defer { folder.delete() }
        let sets = try options.qualities().map { quality in
            (name: quality.rawValue, items: try set.documents.map { try item(for: $0, quality, in: folder) })
        }
        print("""
            \(set.documents.count) invented documents, part \(part.rawValue), \
            \(set.documents.count { $0.acceptedFolders.isEmpty }) fit nowhere
            """)
        try await measure(
            sets, options: options, 
            evaluation: Evaluation(folders: StarterFolders.all, today: set.today, givesExamples: part.isSeries),
            knowsAllFields: true, reminder: part.isForTuning
                ? "It shows what the invented documents contain."
                : "It shows what the documents of the report part contain. Whoever tunes must not read it.")
    }

    /// One page as a photo, several as a PDF of scanned pages without text.
    private func item(for document: EvaluationDocument, _ quality: ScanQuality, in folder: TemporaryFolder) throws -> EvaluationItem {
        let renderer = SampleRenderer()
        let isPhoto = document.pages.count == 1
        let content = isPhoto
            ? try renderer.jpeg(document.pages[0], quality: quality.rendering, exifOrientation: 1)
            : try renderer.pdf(document.pages, quality: quality.rendering, textLayer: nil)
        return EvaluationItem(
            name: document.id, kind: document.kind.rawValue,
            // The app never sees the name, so it may say what is inside.
            file: try folder.add(content, name: "\(document.id)-\(quality.rawValue).\(isPhoto ? "jpg" : "pdf")"),
            expectation: ExpectedFiling(document))
    }
}

extension ExpectedFiling {
    init(_ document: EvaluationDocument) {
        self.init(
            folders: document.acceptedFolders, senders: document.acceptedSenders, dates: document.acceptedDates,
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
