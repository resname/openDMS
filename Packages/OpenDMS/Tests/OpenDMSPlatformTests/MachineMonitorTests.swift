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
