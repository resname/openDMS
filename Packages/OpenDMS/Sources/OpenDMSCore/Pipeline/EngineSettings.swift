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
    /// Whether the measurement showed that the model in use makes few enough mistakes.
    public var modelPassedMeasurement: Bool

    public init(filingAlone: FilingAlone = .automatic, modelPassedMeasurement: Bool = false) {
        self.filingAlone = filingAlone
        self.modelPassedMeasurement = modelPassedMeasurement
    }

    /// - Parameter confirmedDocuments: See `Store.confirmedFilings`.
    public func mayFileAlone(confirmedDocuments: Int) -> Bool {
        switch filingAlone {
        case .on: true
        case .off: false
        case .automatic: modelPassedMeasurement && confirmedDocuments >= Self.neededDocuments
        }
    }
}
