import Foundation

/// Keeps memory small while many pages are read on a busy Mac.
///
/// Vision works with the graphics processor. The system takes that memory back as soon as
/// a processor has time for it. While other programs keep all of them busy, that can take more
/// than a minute, and until then every page adds a few megabytes. Neither a reused buffer nor
/// a higher priority changes that, so this waits.
struct MemoryBrake {
    /// In MB, above what is normal after the first page.
    private static let limit = 150.0, enough = 100.0
    /// Five minutes.
    private static let maximumPauses = 1200

    private let footprint: @Sendable () -> Double
    private let pause: @Sendable () async throws -> Void
    private var pages = 0
    private var normal = 0.0

    /// - Parameters:
    ///   - footprint: In MB. Replaced in tests, like `pause`.
    ///   - pause: Waits a moment, by default a quarter of a second.
    init(
        footprint: @escaping @Sendable () -> Double = Self.footprint,
        pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }
    ) {
        self.footprint = footprint
        self.pause = pause
    }

    /// Call this before Vision reads a page. Returns at once if memory is normal.
    mutating func beforeNextPage() async throws {
        pages += 1
        // The first page loads the models, which stay.
        if pages == 2 { normal = footprint() }
        guard pages > 2, footprint() > normal + Self.limit else { return }
        for _ in 0..<Self.maximumPauses {
            try await pause()
            if footprint() < normal + Self.enough { return }
        }
        // Then the memory belongs to something else, such as another part of the app.
        normal = footprint()
    }

    /// The number that Activity Monitor shows as memory, in MB.
    static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_000_000 : 0
    }
}
