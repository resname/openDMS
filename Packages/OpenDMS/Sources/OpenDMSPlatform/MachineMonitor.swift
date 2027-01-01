import Dispatch
import Foundation
import OpenDMSCore

/// Tells how much work this Mac can take at the moment.
///
/// Every use of `conditions` and `lowMemory` gives a stream of its own.
public final class MachineMonitor: Sendable {
    private let center: NotificationCenter
    private let read: @Sendable () -> MachineConditions

    public convenience init() {
        self.init(center: .default) {
            let info = ProcessInfo.processInfo
            return MachineConditions(lowPowerMode: info.isLowPowerModeEnabled, isHot: Self.isHot(info.thermalState))
        }
    }

    init(center: NotificationCenter, read: @escaping @Sendable () -> MachineConditions) {
        self.center = center
        self.read = read
    }

    public var currentConditions: MachineConditions { read() }

    /// The conditions now and after each change. Whoever reads slowly gets only the latest.
    public var conditions: AsyncStream<MachineConditions> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // The system reports changes of the heat only after it was asked for it once.
            _ = read()
            // One at a time, so the last one to read is also the last one to report.
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let names = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
            nonisolated(unsafe) let observers = names.map { name in
                center.addObserver(forName: name, object: nil, queue: queue) { [read] _ in continuation.yield(read()) }
            }
            continuation.onTermination = { [center] _ in observers.forEach(center.removeObserver) }
            queue.addOperation { [read] in continuation.yield(read()) }
        }
    }

    /// An element each time macOS reports low memory.
    public var lowMemory: AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
            source.setEventHandler { continuation.yield() }
            continuation.onTermination = { _ in source.cancel() }
            source.activate()
        }
    }

    static func isHot(_ state: ProcessInfo.ThermalState) -> Bool {
        state.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }
}
