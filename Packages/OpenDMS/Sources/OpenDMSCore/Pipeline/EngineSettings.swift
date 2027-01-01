/// What the engine has to know to decide whether it may file documents without the user.
public struct EngineSettings: Codable, Equatable, Sendable {
    public enum FilingAlone: String, Codable, Sendable {
        /// The app starts on its own if the model is good enough and the user has confirmed enough.
        case automatic
        case on
        /// Stays until the user changes it, however good the model is. The app must never set it back
        /// to `automatic` on its own.
        case off
    }

    /// How many documents the user has to confirm before the app starts on its own.
    public static let neededDocuments = 30

    /// What the user has chosen. However it is set, only documents for which there is no reason to ask
    /// are filed alone, see `Analysis.reasonsToAsk`.
    public var filingAlone: FilingAlone
    /// `ModelDescriptor.id` of all models that made few enough mistakes in the measurement. All of them,
    /// not only the one in use: the user can choose another model while one answers.
    public var modelsThatPassed: Set<String>

    public init(filingAlone: FilingAlone = .automatic, modelsThatPassed: Set<String> = []) {
        self.filingAlone = filingAlone
        self.modelsThatPassed = modelsThatPassed
    }

    /// - Parameters:
    ///   - confirmedDocuments: See `Store.confirmedFilings`.
    ///   - modelID: Of the model that has answered.
    public func mayFileAlone(confirmedDocuments: Int, modelID: String) -> Bool {
        switch filingAlone {
        case .on: true
        case .off: false
        case .automatic: modelsThatPassed.contains(modelID) && confirmedDocuments >= Self.neededDocuments
        }
    }
}
