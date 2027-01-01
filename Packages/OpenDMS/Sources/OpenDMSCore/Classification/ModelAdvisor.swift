import Foundation

/// A model that the user can choose.
public enum ModelChoice: Codable, Hashable, Sendable {
    case apple, qwen2B, qwen4B, qwen9B
    /// A model in Ollama, on this Mac or on a computer of the own network.
    case http(url: URL, model: String)
}

/// Something that the user should know before choosing.
public enum ModelNote: Equatable, Sendable {
    /// The recommended model makes more mistakes than the one for Macs with more memory.
    case moreDocumentsNeedReview
    /// openDMS has not been tried on a Mac with this little memory.
    case untestedHardware
    /// Nobody has measured how well Apple's model does this work.
    case appleModelUntested
    /// Why Apple's model is not among the alternatives. The user can change some of the reasons.
    case appleModelUnavailable(ClassifierProblem)
}

public struct ModelAdvice: Equatable, Sendable {
    public let recommended: ModelChoice
    /// What else runs on this Mac. Ollama is always possible too, but needs an address first.
    public let alternatives: [ModelChoice]
    public let notes: [ModelNote]
}

/// Says which models suit a Mac. The choice stays with the user: nothing is chosen or
/// downloaded because of this advice alone.
public enum ModelAdvisor {
    /// From how much memory on which models are offered. **The first one is recommended.**
    private static let table: [(gigabytes: UInt64, models: [ModelChoice])] = [
        (0, [.qwen2B]),
        (16, [.qwen4B, .qwen2B]),
        (32, [.qwen4B, .qwen2B, .qwen9B]),
    ]

    /// - Parameters:
    ///   - memoryBytes: `ProcessInfo.physicalMemory`.
    ///   - apple: What `AppleClassifier` says. Apple's model is never recommended.
    public static func advise(memoryBytes: UInt64, apple: ClassifierAvailability) -> ModelAdvice {
        let models = table.last { memoryBytes >= $0.gigabytes << 30 }!.models  // The first row fits always.
        var alternatives = Array(models.dropFirst())
        var notes: [ModelNote] = []
        if models[0] == .qwen2B { notes.append(.moreDocumentsNeedReview) }
        if memoryBytes < 16 << 30 { notes.append(.untestedHardware) }
        switch apple {
        case .available:
            alternatives.append(.apple)
            notes.append(.appleModelUntested)
        case .unavailable(let problem):
            notes.append(.appleModelUnavailable(problem))
        }
        return ModelAdvice(recommended: models[0], alternatives: alternatives, notes: notes)
    }
}
