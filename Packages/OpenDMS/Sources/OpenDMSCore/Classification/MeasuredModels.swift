/// How a model filed the invented letters of the report part of E2, see `docs/experiments/results.md`.
/// The numbers are those with the German starter folders. With the English ones, the same models passed.
public struct MeasuredModel: Equatable, Sendable {
    /// `ModelDescriptor.id`.
    public let id: String
    /// The revision of its files that was measured.
    public let revision: String
    /// `PromptBuilder.version` of the run.
    public let promptVersion: String
    /// Of the letters in series, in three picture qualities together, with the complete rule for
    /// automatic filing. Each letter was either asked about or filed alone.
    public let asked, filedAlone: Int
    /// Part of `filedAlone`. The same letter in two qualities counts twice.
    public let filedAloneWrong: Int
    /// By the rule in section 13 of the design, which was fixed before the run. Only such a model
    /// may begin to file alone without the user switching that on.
    public let passed: Bool
}

/// The only list of results that the app uses. A model that is not in it was not measured.
public enum MeasuredModels {
    public static let all = [
        MeasuredModel(
            id: "qwen3.5-2b", revision: "93760be4f1f69842a46bc13dbdc0f19e291392a3", promptVersion: "en-3",
            asked: 120, filedAlone: 24, filedAloneWrong: 0, passed: true),
        MeasuredModel(
            id: "qwen3.5-4b", revision: "32f3e8ecf65426fc3306969496342d504bfa13f3", promptVersion: "en-3",
            asked: 105, filedAlone: 39, filedAloneWrong: 2, passed: true),
        MeasuredModel(
            id: "qwen3.5-9b", revision: "938d8919941c6e7efd3c7150eff7fe9d12afa631", promptVersion: "en-3",
            asked: 135, filedAlone: 9, filedAloneWrong: 0, passed: true),
    ]

    /// - Parameter revision: Nil if the app does not know it, as for Apple's model and for Ollama.
    /// - Returns: Nil for a model that was not measured in exactly this revision and with this prompt.
    public static func result(
        for id: String, revision: String?, promptVersion: String = PromptBuilder.version
    ) -> MeasuredModel? {
        all.first { $0.id == id && $0.revision == revision && $0.promptVersion == promptVersion }
    }
}
