import FoundationModels
import OpenDMSCore

/// Apple's on-device model. `PrivateCloudComputeLanguageModel` is never used.
public struct AppleClassifier: DocumentClassifier {
    // The permissive guardrails only change plain `String` responses. With the fixed
    // structure used here they behave like `.default`, so a refusal can still happen.
    private let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    public init() {}

    public var descriptor: ModelDescriptor {
        ModelDescriptor(id: "apple", displayName: "Apple Intelligence", contextTokens: model.contextSize)
    }

    public func availability() async -> ClassifierAvailability {
        Self.availability(model.availability)
    }

    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        if case .unavailable(let problem) = await availability() {
            throw ClassifierError.unavailable(problem)
        }
        return try await SessionClassifier(model: model).classify(request)
    }

    /// The system loads and unloads its model itself.
    public func unload() async {}

    static func availability(_ system: SystemLanguageModel.Availability) -> ClassifierAvailability {
        switch system {
        case .available: .available
        case .unavailable(.deviceNotEligible): .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled): .unavailable(.appleIntelligenceOff)
        case .unavailable(.modelNotReady): .unavailable(.notReady)
        case .unavailable: .unavailable(.notReady)
        }
    }
}
