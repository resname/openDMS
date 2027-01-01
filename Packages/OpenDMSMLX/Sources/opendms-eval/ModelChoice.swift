import Foundation
import OpenDMSCore
import OpenDMSMLX
import OpenDMSPlatform
import Synchronization

/// A model that can be measured, by the name used in the options and in the tables.
enum ModelChoice: String, CaseIterable {
    case qwen2B = "2b", qwen4B = "4b", qwen9B = "9b", apple

    /// Nil for Apple's model, which belongs to the system.
    var localModel: LocalModel? {
        switch self {
        case .qwen2B: ModelCatalog.qwen2B
        case .qwen4B: ModelCatalog.qwen4B
        case .qwen9B: ModelCatalog.qwen9B
        case .apple: nil
        }
    }

    /// Ready to answer. Nil if the user does not want the download.
    func classifier(in storage: ModelStorage) async throws -> (any DocumentClassifier)? {
        let classifier: any DocumentClassifier
        if let localModel {
            guard let directory = try await storage.folder(for: localModel) else { return nil }
            classifier = MLXClassifier(model: localModel, directory: directory)
        } else {
            classifier = AppleClassifier()
        }
        if case .unavailable(let problem) = try await classifier.availability() {
            throw ModelNotAvailable(model: rawValue, problem: problem)
        }
        return classifier
    }
}

struct ModelNotAvailable: Error {
    let model: String
    let problem: ClassifierProblem
}

/// The folder with the downloaded models.
struct ModelStorage {
    let root: URL

    /// Where a model is, after downloading it if necessary. Nil if the user does not want that.
    func folder(for model: LocalModel) async throws -> URL? {
        let downloader = ModelDownloader(root: root, session: URLSession(configuration: .ephemeral))
        let directory = await downloader.directory(for: model)
        print("Models are stored in \(withoutHomeFolder(root.path(percentEncoded: false)))")
        if await downloader.isComplete(model) { return directory }

        print("""
            \(model.descriptor.displayName) is not there yet, or not completely.
            Download it from huggingface.co? \(model.totalSize.formatted(.byteCount(style: .file))) in total. [y/N]
            """, terminator: " ")
        guard let answer = readLine()?.lowercased(), ["y", "yes"].contains(answer) else {
            print("Nothing was downloaded.")
            return nil
        }
        let progress = ProgressLine()
        defer { print() }
        return try await downloader.download(model) { progress.show($0) }
    }
}

/// One line in the terminal that counts up.
private final class ProgressLine: Sendable {
    private let shown = Mutex(-1)

    func show(_ share: Double) {
        let percent = Int(share * 100)
        shown.withLock { shown in
            guard percent != shown else { return }
            shown = percent
            print("\rDownloaded \(percent) %", terminator: "")
            fflush(stdout)
        }
    }
}
