import Synchronization
import Testing
@testable import OpenDMSPlatform

/// Plays back what the footprint is at each look, and counts the pauses. Nobody looks before
/// the first page.
private final class Memory: Sendable {
    private let state: Mutex<(values: [Double], pauses: Int)>
    var pauses: Int { state.withLock { $0.pauses } }
    init(_ values: [Double]) { state = Mutex((values, 0)) }

    /// The last value stays.
    func next() -> Double { state.withLock { $0.values.count > 1 ? $0.values.removeFirst() : $0.values[0] } }
    func brake() -> MemoryBrake {
        MemoryBrake(footprint: { self.next() }, pause: { self.state.withLock { $0.pauses += 1 } })
    }
}

@Test func doesNotWaitAsLongAsMemoryIsNormal() async throws {
    let memory = Memory([200, 250, 340, 200, 349])
    var brake = memory.brake()
    try await brake.beforeNextPage()
    for _ in 1...5 { try await brake.beforeNextPage() }
    #expect(memory.pauses == 0)
}

@Test func waitsUntilTheSystemHasTakenMemoryBack() async throws {
    let memory = Memory([200, 351, 351, 340, 299, 340])
    var brake = memory.brake()
    try await brake.beforeNextPage()
    try await brake.beforeNextPage()
    try await brake.beforeNextPage()
    #expect(memory.pauses == 3)
    try await brake.beforeNextPage()
    #expect(memory.pauses == 3)
}

/// The memory can also belong to another part of the app.
@Test func waitsThirtySecondsAtMostForAFile() async throws {
    let memory = Memory([200, 1000])
    var brake = memory.brake()
    for _ in 1...10 { try await brake.beforeNextPage() }
    #expect(memory.pauses == 120)
}

/// The limit is for all pages together.
@Test func addsUpThePausesOfAllPages() async throws {
    let slow = [351.0] + Array(repeating: 351, count: 49) + [200]
    let memory = Memory([200] + slow + slow + slow + slow)
    var brake = memory.brake()
    for _ in 1...10 { try await brake.beforeNextPage() }
    #expect(memory.pauses == 120)
}

/// In a process of its own, because other tests give back memory at the same time.
@Test func measuresTheMemoryOfThisProcess() async {
    await #expect(processExitsWith: .success) {
        let before = MemoryBrake.footprint()
        #expect(before > 1 && before < 100_000)
        let block = [UInt8](repeating: 1, count: 200_000_000)
        #expect(MemoryBrake.footprint() > before + 150)
        withExtendedLifetime(block) {}
    }
}
