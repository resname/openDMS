import Testing

/// Lets at most two tests use Vision at the same time. Vision fails with `e5rtError` if the graphics
/// processor is busy, and then a test would say nothing about the code.
struct VisionLimit: TestTrait, TestScoping {
    private actor Line {
        static let shared = Line()
        private var free = 2
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
        }
        func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await Line.shared.enter()
        do {
            try await function()
        } catch {
            await Line.shared.leave()
            throw error
        }
        await Line.shared.leave()
    }
}

extension Trait where Self == VisionLimit {
    /// For every test that reads an image.
    static var usesVision: Self { Self() }
}
