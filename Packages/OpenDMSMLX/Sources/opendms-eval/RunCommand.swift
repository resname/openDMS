import Foundation
import OpenDMSCore
import OpenDMSPlatform

/// Measures with the documents of a folder, which can be real ones. Reads them only.
struct RunCommand {
    let options: Options

    func run() async throws {
        let root = try options.folder()
        let (folders, areStarterFolders) = try DocumentFolder.configuredFolders(in: root)
        let (items, skipped) = try DocumentFolder.items(in: root, folders: folders)
        if items.isEmpty { throw UsageError(message: "There are no documents in the subfolders.") }
        print("\(items.count) documents. Skipped: \(skipped) other items.")
        // Without the names of the user's own folders, because the output may be passed on.
        print("Folders: \(folders.count), \(areStarterFolders ? "the starter set" : "from \(DocumentFolder.settings)")")

        try await measure(
            [("", items)], options: options, evaluation: Evaluation(folders: folders, today: CalendarDate(.now)),
            knowsAllFields: false,
            reminder: "It contains personal data: names of files and senders, dates and titles. Do not pass it on.")
    }
}

/// Runs every model over every set of items and prints the report.
///
/// - Parameter reminder: What to know about the file with details, if one is written.
func measure(
    _ sets: [(name: String, items: [EvaluationItem])], options: Options, evaluation: Evaluation, knowsAllFields: Bool,
    reminder: String
) async throws {
    let storage = ModelStorage(root: options.modelsFolder)
    var classifiers: [(name: String, classifier: any DocumentClassifier)] = []
    for model in try options.modelChoices() {
        guard let classifier = try await model.classifier(in: storage) else { return }
        classifiers.append((model.rawValue, classifier))
    }
    let details = try options.details.map { try DetailsFile(new: $0) }
    if let file = options.details {
        try details?.append(Report.detailsHeader)
        print("Details of every document go to \(withoutHomeFolder(file.path(percentEncoded: false)))\n\(reminder)")
    }
    print("System  \(Machine.description)\nPrompt  \(PromptBuilder.version)\n")

    var rows: [Report.Row] = []
    for (model, classifier) in classifiers {
        for set in sets {
            let name = set.name.isEmpty ? model : "\(model) \(set.name)"
            rows.append(try await evaluation.measure(set.items, as: name, with: classifier, details: details))
        }
        try await classifier.unload()
    }
    print(Report(rows: rows, knowsAllFields: knowsAllFields).text)
}

/// A folder whose subfolders are named like the folder that is right for their documents.
enum DocumentFolder {
    /// For documents that fit into no folder.
    static let review = "_Review"
    static let settings = "folders.json"

    /// From `folders.json`, or the starter set.
    static func configuredFolders(in root: URL) throws -> (folders: [Folder], areStarterFolders: Bool) {
        struct Entry: Decodable {
            let name, description: String
            let subfolderPerYear: Bool?
        }
        let file = root.appending(path: settings)
        guard try CoordinatedFileStore().entry(at: file) != nil else { return (StarterFolders.all, true) }
        guard let data = try? Data(contentsOf: file) else {
            throw UsageError(message: "\(settings) cannot be read.")
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data), !entries.isEmpty else {
            throw UsageError(message: """
                \(settings) must be a list like
                [{"name": "Steuern", "description": "Einkommensteuer, Finanzamt", "subfolderPerYear": true}]
                """)
        }
        let folders = entries.map {
            Folder(
                id: FolderID(), path: $0.name, fileID: nil, details: $0.description,
                subfolderPerYear: $0.subfolderPerYear ?? false, isActive: true)
        }
        return (folders, false)
    }

    /// The documents, and how many other items there are: other types, deeper folders, and
    /// files that are in no subfolder.
    static func items(in root: URL, folders: [Folder]) throws -> (items: [EvaluationItem], skipped: Int) {
        let store = CoordinatedFileStore()
        guard try store.entry(at: root)?.isDirectory == true else { throw UsageError(message: "There is no such folder.") }
        let entries = try store.list(root).filter { !$0.isHidden && $0.url.lastPathComponent != settings }
        let subfolders = entries.filter(\.isDirectory)
        let unknown = subfolders.count { entry in
            let name = entry.url.lastPathComponent
            return name != review && !folders.contains { $0.path == name }
        }
        // Without the names, because this may be passed on.
        guard unknown == 0 else {
            throw UsageError(message: """
                Subfolders with an unknown name: \(unknown). Name them like a folder in \(settings), or \(review).
                Without \(settings), the names are: \(StarterFolders.all.map(\.path).joined(separator: ", ")).
                """)
        }
        var items: [EvaluationItem] = []
        var skipped = entries.count - subfolders.count
        for subfolder in subfolders.sorted(by: { $0.url.path() < $1.url.path() }) {
            let name = subfolder.url.lastPathComponent
            let files = try store.list(subfolder.url).filter { !$0.isHidden }
            let documents = files.filter { $0.kind != nil }.sorted { $0.url.path() < $1.url.path() }
            skipped += files.count - documents.count
            items += documents.map {
                EvaluationItem(
                    name: "\(name)/\($0.url.lastPathComponent)", kind: "", file: $0.url,
                    expectation: ExpectedFiling(folders: name == review ? [] : [name]))
            }
        }
        return (items, skipped)
    }
}
