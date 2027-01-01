import Foundation
import FoundationModels
import OpenDMSCore

/// Classifies through Apple's `LanguageModelSession`. Shared by Apple's model and Qwen.
public struct SessionClassifier<Model: LanguageModel>: Sendable {
    private let model: Model
    private let maximumResponseTokens: Int

    public init(model: Model, maximumResponseTokens: Int = 300) {
        self.model = model
        self.maximumResponseTokens = maximumResponseTokens
    }

    /// Uses a fresh session, so no document can influence the next one.
    ///
    /// - Throws: `ClassifierError` for refusals, too long documents and unusable answers.
    ///   Other errors are passed on.
    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        let schema = try AnswerSchema.make(folderNames: request.folderNames)
        let session = LanguageModelSession(model: model, instructions: request.instructions)
        let content: GeneratedContent
        do {
            content = try await session.respond(
                to: Prompt(request.documentText),
                schema: schema,
                includeSchemaInPrompt: false,  // The instructions describe the fields.
                options: GenerationOptions(
                    samplingMode: .greedy, temperature: 0, maximumResponseTokens: maximumResponseTokens)
            ).content
        } catch {
            throw classifierError(for: error) ?? error
        }
        do {
            return try JSONDecoder().decode(ClassificationAnswer.self, from: Data(content.jsonString.utf8))
        } catch {
            throw ClassifierError.invalidAnswer
        }
    }
}

/// The structure that the model has to fill, in the order of the prompt.
enum AnswerSchema {
    static let fields = [
        "documentType", "sender", "date", "referenceYear", "title", "tags", "folder", "suggestedFolder",
    ]
    static let maxTags = 3

    static func make(folderNames: [String]) throws -> GenerationSchema {
        let text = DynamicGenerationSchema(type: String.self)
        let tags = DynamicGenerationSchema(arrayOf: text, maximumElements: maxTags)
        // `NONE` comes first because the MLX adapter works out from the first name how many
        // tokens it keeps back. The length of a folder's name must not change that.
        let folder = DynamicGenerationSchema(name: "Folder", anyOf: [PromptBuilder.noFolder] + folderNames)
        let root = DynamicGenerationSchema(
            name: "Document",
            properties: fields.map { field in
                let schema = switch field {
                case "tags": tags
                case "folder": folder
                default: text
                }
                return DynamicGenerationSchema.Property(name: field, schema: schema)
            })
        return try GenerationSchema(root: root, dependencies: [])
    }
}

/// Nil for errors that say nothing about the document.
private func classifierError(for error: any Error) -> ClassifierError? {
    switch error {
    case LanguageModelError.refusal, LanguageModelError.guardrailViolation: .refused
    case LanguageModelError.contextSizeExceeded: .contextTooLong
    case is GeneratedContent.ParsingError: .invalidAnswer
    default: (FormerErrors() as any ErrorMapping).classifierError(for: error)
    }
}

private protocol ErrorMapping {
    func classifierError(for error: any Error) -> ClassifierError?
}

/// The errors of macOS 26. They are deprecated but still in the framework, and nothing
/// promises that they are never thrown. The protocol keeps the compiler from warning.
private struct FormerErrors: ErrorMapping {
    @available(macOS, deprecated: 27.0)
    func classifierError(for error: any Error) -> ClassifierError? {
        switch error as? LanguageModelSession.GenerationError {
        case .refusal, .guardrailViolation: .refused
        case .exceededContextWindowSize: .contextTooLong
        case .decodingFailure: .invalidAnswer
        default: nil
        }
    }
}
