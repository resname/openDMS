import Foundation
import OpenDMSCore
import Testing
@testable import opendms_eval

private struct Busy: Error {}

@Test func repeatsADocumentThatCouldNotBeMeasured() async throws {
    var calls = 0
    let value = try await Evaluation.repeating(pause: .zero) {
        calls += 1
        if calls < 3 { throw Busy() }
        return calls
    }
    #expect(value == 3)
}

@Test func givesUpAfterThreeFailures() async {
    var calls = 0
    await #expect(throws: Busy.self) {
        try await Evaluation.repeating(pause: .zero) { calls += 1; throw Busy() }
    }
    #expect(calls == 3)
}
