import FoundationModels
import OpenDMSCore
import Testing

@testable import OpenDMSPlatform

@Test func mapsTheReasonsOfTheSystem() {
    #expect(AppleClassifier.availability(.available) == .available)
    #expect(AppleClassifier.availability(.unavailable(.deviceNotEligible)) == .unavailable(.deviceNotEligible))
    #expect(AppleClassifier.availability(.unavailable(.appleIntelligenceNotEnabled))
        == .unavailable(.appleIntelligenceOff))
    #expect(AppleClassifier.availability(.unavailable(.modelNotReady)) == .unavailable(.notReady))
}

/// In a virtual machine the system says that the device is not eligible.
@Test func reportsWhatTheSystemSays() async {
    let expected = AppleClassifier.availability(SystemLanguageModel.default.availability)
    #expect(await AppleClassifier().availability() == expected)
}

@Test func takesTheContextSizeFromTheSystem() {
    #expect(AppleClassifier().descriptor.contextTokens == SystemLanguageModel.default.contextSize)
}

@Test(.enabled(if: !SystemLanguageModel.default.isAvailable))
func saysWhyItCannotClassify() async throws {
    let classifier = AppleClassifier()
    guard case .unavailable(let problem) = await classifier.availability() else { return }
    let request = ClassificationRequest(instructions: "File it.", documentText: "Rechnung", folderNames: ["Auto"])
    await #expect(throws: ClassifierError.unavailable(problem)) { try await classifier.classify(request) }
}
