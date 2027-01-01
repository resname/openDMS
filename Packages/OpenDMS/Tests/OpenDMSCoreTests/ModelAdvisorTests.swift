import OpenDMSCore
import Testing

private func advice(gigabytes: UInt64, apple: ClassifierAvailability = .available) -> ModelAdvice {
    ModelAdvisor.advise(memoryBytes: gigabytes << 30, apple: apple)
}

@Test(arguments: [8, 12, 15] as [UInt64])
func recommendsTheSmallModelForLittleMemory(gigabytes: UInt64) {
    let advice = advice(gigabytes: gigabytes)
    #expect(advice.recommended == .qwen2B)
    #expect(advice.alternatives == [.apple])
    #expect(advice.notes == [.moreDocumentsNeedReview, .untestedHardware, .appleModelUntested])
}

@Test(arguments: [16, 18, 24, 31] as [UInt64])
func recommendsTheMiddleModelFrom16GB(gigabytes: UInt64) {
    let advice = advice(gigabytes: gigabytes)
    #expect(advice.recommended == .qwen4B)
    #expect(advice.alternatives == [.qwen2B, .apple])
    #expect(advice.notes == [.appleModelUntested])
}

@Test(arguments: [32, 64, 128] as [UInt64])
func offersTheLargeModelFrom32GB(gigabytes: UInt64) {
    let advice = advice(gigabytes: gigabytes)
    #expect(advice.recommended == .qwen4B)
    #expect(advice.alternatives == [.qwen2B, .qwen9B, .apple])
}

/// The limits count what is there, not what the box says.
@Test func countsEveryByte() {
    #expect(ModelAdvisor.advise(memoryBytes: 16 << 30 - 1, apple: .available).recommended == .qwen2B)
    #expect(ModelAdvisor.advise(memoryBytes: 0, apple: .available).recommended == .qwen2B)
}

@Test(arguments: [8, 16, 64] as [UInt64], [.deviceNotEligible, .appleIntelligenceOff, .notReady] as [ClassifierProblem])
func saysWhyApplesModelIsNotOffered(gigabytes: UInt64, problem: ClassifierProblem) {
    let without = advice(gigabytes: gigabytes, apple: .unavailable(problem))
    let with = advice(gigabytes: gigabytes)
    #expect(without.recommended == with.recommended)
    #expect(without.alternatives == with.alternatives.filter { $0 != .apple })
    #expect(without.notes == with.notes.filter { $0 != .appleModelUntested } + [.appleModelUnavailable(problem)])
}
