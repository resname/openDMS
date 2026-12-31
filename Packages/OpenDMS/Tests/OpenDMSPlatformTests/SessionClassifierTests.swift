import Foundation
import FoundationModels
import OpenDMSCore
import OpenDMSPlatform
import Synchronization
import Testing

/// A model that writes a prepared text or fails, so that the real session runs.
private struct StubModel: LanguageModel {
    let outcome: Result<String, any Error>
    let requests = RequestLog()
    let capabilities = LanguageModelCapabilities([.guidedGeneration])
    let executorConfiguration = Executor.Configuration()

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable {}

        init(configuration: Configuration) {}

        func respond(
            to request: LanguageModelExecutorGenerationRequest, model: StubModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            model.requests.append(request)
            await channel.send(.response(action: .appendText(try model.outcome.get(), tokenCount: 1)))
        }
    }
}

private final class RequestLog: Sendable {
    private let requests = Mutex<[LanguageModelExecutorGenerationRequest]>([])
    var all: [LanguageModelExecutorGenerationRequest] { requests.withLock { $0 } }
    func append(_ request: LanguageModelExecutorGenerationRequest) { requests.withLock { $0.append(request) } }
}

private struct OtherError: Error {}

private let request = ClassificationRequest(
    instructions: "File it.", documentText: "Rechnung", folderNames: ["Auto", "Wohnen"])
private let answer = """
    {"documentType": "Rechnung", "sender": "Werkstatt", "date": "2026-05-04", "referenceYear": "2026", \
    "title": "Inspektion", "tags": ["Auto", "Werkstatt"], "folder": "Auto", "suggestedFolder": ""}
    """

private func classify(_ outcome: Result<String, any Error>) async throws -> ClassificationAnswer {
    try await SessionClassifier(model: StubModel(outcome: outcome)).classify(request)
}

@Test func returnsTheAnswerOfTheModel() async throws {
    #expect(try await classify(.success(answer)) == ClassificationAnswer(
        documentType: "Rechnung", sender: "Werkstatt", date: "2026-05-04", referenceYear: "2026",
        title: "Inspektion", tags: ["Auto", "Werkstatt"], folder: "Auto", suggestedFolder: ""))
}

@Test func startsFreshForEveryDocument() async throws {
    let model = StubModel(outcome: .success(answer))
    let classifier = SessionClassifier(model: model)
    _ = try await classifier.classify(request)
    _ = try await classifier.classify(request)
    #expect(model.requests.all.map(\.transcript.count) == [2, 2], "instructions and one document")
    let last = try #require(model.requests.all.last)
    #expect(last.generationOptions.samplingMode == .greedy)
    #expect(last.generationOptions.temperature == 0)
    #expect(last.generationOptions.maximumResponseTokens == 300)
    #expect(last.contextOptions.includeSchemaInPrompt == false)
}

@Test func usesTheTokenLimitItIsGiven() async throws {
    let model = StubModel(outcome: .success(answer))
    _ = try await SessionClassifier(model: model, maximumResponseTokens: 600).classify(request)
    #expect(model.requests.all.last?.generationOptions.maximumResponseTokens == 600)
}

@Test(arguments: ["", "Rechnung", String(answer.prefix(60)), "{\"folder\": \"Auto\"}"])
func reportsAnUnusableAnswer(text: String) async {
    await #expect(throws: ClassifierError.invalidAnswer) { try await classify(.success(text)) }
}

@Test func mapsTheErrorsOfTheFramework() async {
    let cases: [(any Error, ClassifierError)] = [
        (LanguageModelError.refusal(.init(explanation: "", debugDescription: "")), .refused),
        (LanguageModelError.guardrailViolation(.init(debugDescription: "")), .refused),
        (LanguageModelError.contextSizeExceeded(.init(contextSize: 1, tokenCount: 2, debugDescription: "")),
         .contextTooLong),
        (GeneratedContent.ParsingError(rawContent: "", debugDescription: ""), .invalidAnswer),
    ]
    for (error, expected) in cases {
        await #expect(throws: expected) { try await classify(.failure(error)) }
    }
}

/// The framework still declares the errors of macOS 26. Deprecated, so that using
/// them here gives no warning.
@available(macOS, deprecated: 27.0)
@Test func mapsTheOlderErrorsOfTheFramework() async {
    typealias Old = LanguageModelSession.GenerationError
    let context = Old.Context(debugDescription: "")
    let cases: [(Old, ClassifierError)] = [
        (.refusal(.init(transcriptEntries: []), context), .refused),
        (.guardrailViolation(context), .refused),
        (.exceededContextWindowSize(context), .contextTooLong),
        (.decodingFailure(context), .invalidAnswer),
    ]
    for (error, expected) in cases {
        await #expect(throws: expected) { try await classify(.failure(error)) }
    }
}

@Test func passesOtherErrorsOn() async {
    await #expect(throws: OtherError.self) { try await classify(.failure(OtherError())) }
}
