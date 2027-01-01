/// A classifier for tests: it gives the prepared answers one after the other.
public actor ScriptedClassifier: DocumentClassifier {
    public nonisolated let descriptor = ModelDescriptor(id: "scripted", displayName: "Scripted", contextTokens: 4096)

    /// What it was asked so far.
    public private(set) var requests: [ClassificationRequest] = []
    private var answers: [Result<ClassificationAnswer, ClassifierError>]

    public init(answers: [Result<ClassificationAnswer, ClassifierError>]) {
        self.answers = answers
    }

    public func availability() -> ClassifierAvailability {
        .available
    }

    /// Fails with `.unavailable(.notReady)` once all answers are used up.
    public func classify(_ request: ClassificationRequest) throws -> ClassificationAnswer {
        requests.append(request)
        guard !answers.isEmpty else { throw ClassifierError.unavailable(.notReady) }
        return try answers.removeFirst().get()
    }

    public func unload() {}
}
