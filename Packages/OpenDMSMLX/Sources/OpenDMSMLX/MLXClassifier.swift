import Foundation
import MLX
import MLXFoundationModels
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import OpenDMSCore
import OpenDMSPlatform
import Tokenizers

/// Qwen in this process, through MLX. Loads the model with the first document.
///
/// Reads the model from the given folder only and never opens a connection.
///
/// No penalty for repeated words applies, which would spoil dates such as `2026-06-22`. Qwen3.5
/// recommends one, but the adapter sets none by itself, and the file that names it,
/// `generation_config.json`, is not downloaded.
public actor MLXClassifier: DocumentClassifier {
    /// Twice the usual limit, because the MLX adapter keeps part of it back. It forces the
    /// answer to a close when 8 times the tokens of the shortest valid answer are left:
    /// about 200, because `AnswerSchema` puts `NONE` before the folders. From there on the
    /// model can only write quotes, brackets and digits. With 300, that hit normal answers
    /// of 100 to 130 tokens and filled their last fields with digits.
    private static let maximumResponseTokens = 600

    public nonisolated let descriptor: OpenDMSCore.ModelDescriptor

    private let model: LocalModel
    private let directory: URL
    private let languageModel: MLXLanguageModel
    private let session: SessionClassifier<MLXLanguageModel>

    public init(model: LocalModel, directory: URL) {
        descriptor = model.descriptor
        self.model = model
        self.directory = directory
        languageModel = MLXLanguageModel(
            configuration: ModelConfiguration(directory: directory),
            capabilities: [.guidedGeneration],
            weightsLocation: { _ in directory },
            load: { _, progress in
                let container = try await loadModelContainer(
                    from: directory, using: #huggingFaceTokenizerLoader(), progress: progress)
                await container.update { $0.processor = NoThinking(processor: $0.processor) }
                return container
            })
        session = SessionClassifier(model: languageModel, maximumResponseTokens: Self.maximumResponseTokens)
    }

    public func availability() -> ClassifierAvailability {
        model.isComplete(in: directory) ? .available : .unavailable(.notDownloaded)
    }

    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        guard model.isComplete(in: directory) else { throw ClassifierError.unavailable(.notDownloaded) }
        return try await session.classify(request)
    }

    /// Frees the memory of the model. The next document loads it again.
    public func unload() async {
        await languageModel.evict()
        MLX.Memory.clearCache()
    }
}

/// Tells the chat template that the model must not think before it answers.
///
/// The template of 4B and 9B asks for thinking unless told otherwise, and the MLX adapter
/// does not tell it when the answer has a fixed structure. The model then writes its
/// answer as if it were still thinking, and invents more.
private struct NoThinking: UserInputProcessor {
    let processor: any UserInputProcessor

    func prepare(input: UserInput) async throws -> LMInput {
        var input = input
        input.additionalContext = (input.additionalContext ?? [:]).merging(["enable_thinking": false]) { $1 }
        return try await processor.prepare(input: input)
    }
}
