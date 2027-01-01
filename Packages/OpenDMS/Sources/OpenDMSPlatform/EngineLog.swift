import OpenDMSCore
import os

/// Writes what the engine does to the system log, for `EngineParts.log`.
public enum EngineLog {
    private static let logger = Logger(subsystem: "openDMS", category: "engine")

    /// Everything is public in the log, because an event has nothing but IDs, states and numbers.
    public static func write(_ event: EngineEvent) {
        switch event {
        case .started, .stopped, .recovered, .processed: logger.info("\(text(event), privacy: .public)")
        case .paused, .failed: logger.error("\(text(event), privacy: .public)")
        }
    }

    static func text(_ event: EngineEvent) -> String {
        switch event {
        case .started: "started"
        case .stopped: "stopped"
        case .recovered(let outcomes, let open): "recovery: \(outcomes) settled, \(open) open"
        case .processed(let id, let outcome): "document \(id.rawValue.uuidString): \(outcome)"
        case .paused(let status): "paused: \(status)"
        case .failed(let error): "failed: \(error)"
        }
    }
}
