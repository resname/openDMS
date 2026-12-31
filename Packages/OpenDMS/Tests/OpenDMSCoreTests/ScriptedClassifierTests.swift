import OpenDMSCore
import Testing

@Test func answersInTheScriptedOrderAndThenReportsItself() async throws {
    let classifier = ScriptedClassifier(answers: [.success(.fixture(title: "eins")), .failure(.refused)])
    let request = ClassificationRequest(instructions: "", documentText: "", folderNames: [])
    #expect(await classifier.availability() == .available)
    #expect(try await classifier.classify(request).title == "eins")
    await #expect(throws: ClassifierError.refused) { try await classifier.classify(request) }
    await #expect(throws: ClassifierError.unavailable(.notReady)) { try await classifier.classify(request) }
}
