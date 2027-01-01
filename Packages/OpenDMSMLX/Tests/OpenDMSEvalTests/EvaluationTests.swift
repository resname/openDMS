import Foundation
import OpenDMSCore
import Testing
@testable import opendms_eval

private struct Busy: Error {}

@Test func repeatsADocumentThatCouldNotBeMeasured() async throws {
    var calls = 0, repeats = 1
    let value = try await Evaluation.repeating(pause: .zero, count: &repeats) {
        calls += 1
        if calls < 3 { throw Busy() }
        return calls
    }
    #expect(value == 3)
    #expect(repeats == 3, "Added to those before")
}

@Test func givesUpAfterThreeFailures() async {
    var calls = 0, repeats = 0
    await #expect(throws: Busy.self) {
        try await Evaluation.repeating(pause: .zero, count: &repeats) { calls += 1; throw Busy() }
    }
    #expect(calls == 3 && repeats == 2)
}
