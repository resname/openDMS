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
@Test func waitsOnlyOnceForMemoryThatStays() async throws {
    let memory = Memory([200, 1000])
    var brake = memory.brake()
    try await brake.beforeNextPage()
    try await brake.beforeNextPage()
    try await brake.beforeNextPage()
    let pauses = memory.pauses
    #expect(pauses == 1200)
    for _ in 1...10 { try await brake.beforeNextPage() }
    #expect(memory.pauses == pauses)
}

@Test func measuresTheMemoryOfThisProcess() {
    let before = MemoryBrake.footprint()
    #expect(before > 1 && before < 100_000)
    let block = [UInt8](repeating: 1, count: 200_000_000)
    #expect(MemoryBrake.footprint() > before + 100)
    withExtendedLifetime(block) {}
}
