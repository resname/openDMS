import Foundation
import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

@Test func isHotFromSeriousOn() {
    #expect(!MachineMonitor.isHot(.nominal))
    #expect(!MachineMonitor.isHot(.fair))
    #expect(MachineMonitor.isHot(.serious))
    #expect(MachineMonitor.isHot(.critical))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
] as [Notification.Name])
func reportsTheConditionsNowAndAfterEachChange(name: Notification.Name) async {
    let center = NotificationCenter()
    let current = Mutex(MachineConditions(lowPowerMode: false, isHot: false))
    let read = { @Sendable in current.withLock { $0 } }
    var conditions = MachineMonitor(center: center, read: read).conditions.makeAsyncIterator()
    #expect(await conditions.next() == MachineConditions(lowPowerMode: false, isHot: false))

    current.withLock { $0 = MachineConditions(lowPowerMode: true, isHot: true) }
    center.post(name: name, object: nil)
    #expect(await conditions.next() == MachineConditions(lowPowerMode: true, isHot: true))
}

@Test(.timeLimit(.minutes(1))) func stopsObservingWhenTheStreamEnds() async throws {
    let center = CountingCenter()
    let monitor = MachineMonitor(center: center) { MachineConditions(lowPowerMode: false, isHot: false) }
    let reading = Task { for await _ in monitor.conditions {} }
    while center.observers != 2 { try await Task.sleep(for: .milliseconds(1)) }
    reading.cancel()
    await reading.value
    while center.observers != 0 { try await Task.sleep(for: .milliseconds(1)) }
}

private final class CountingCenter: NotificationCenter, @unchecked Sendable {
    private let count = Mutex(0)
    var observers: Int { count.withLock { $0 } }

    override func addObserver(
        forName name: NSNotification.Name?, object: Any?, queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        count.withLock { $0 += 1 }
        return super.addObserver(forName: name, object: object, queue: queue, using: block)
    }

    override func removeObserver(_ observer: Any) {
        count.withLock { $0 -= 1 }
        super.removeObserver(observer)
    }
}
