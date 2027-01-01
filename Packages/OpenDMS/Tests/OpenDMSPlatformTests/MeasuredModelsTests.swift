import OpenDMSCore
import OpenDMSPlatform
import Testing

/// Fails after a change of a model or of the prompt: the old numbers then say nothing, and the app
/// asks about every document until the model is measured again.
@Test(arguments: [
    (ModelCatalog.qwen2B, 24, 0), (ModelCatalog.qwen4B, 39, 2), (ModelCatalog.qwen9B, 9, 0),
])
func everyOfferedModelIsMeasured(model: LocalModel, filedAlone: Int, wrong: Int) throws {
    let result = try #require(MeasuredModels.result(for: model.descriptor.id, revision: model.revision))
    #expect(result.filedAlone == filedAlone && result.filedAloneWrong == wrong && result.passed)
    // 48 letters in three qualities.
    #expect(result.asked + result.filedAlone == 144)
}

@Test func aModelThatChangedIsNotMeasured() {
    let model = ModelCatalog.qwen4B, id = model.descriptor.id
    #expect(MeasuredModels.result(for: id, revision: model.revision, promptVersion: "en-3") != nil)
    #expect(MeasuredModels.result(for: id, revision: model.revision, promptVersion: "en-4") == nil)
    #expect(MeasuredModels.result(for: id, revision: ModelCatalog.qwen2B.revision) == nil)
    #expect(MeasuredModels.result(for: "qwen3.5:4b", revision: model.revision) == nil)
    // Apple's model and models in Ollama have no revision that the app knows.
    #expect(MeasuredModels.result(for: id, revision: nil) == nil)
}

@Test func everyModelIsListedOnce() {
    #expect(MeasuredModels.all.count == 3 && Set(MeasuredModels.all.map(\.id)).count == 3)
}
