import Darwin
import Foundation

/// The Mac that this runs on, and the memory of this process.
enum Machine {
    static var description: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let memory = ProcessInfo.processInfo.physicalMemory / (1 << 30)
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var chip = [UInt8](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &chip, &size, nil, 0)
        return "\(String(decoding: chip.prefix { $0 != 0 }, as: UTF8.self)), \(memory) GB, "
            + "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// `phys_footprint`, the number that Activity Monitor shows as memory, in bytes.
    static var memoryFootprint: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS, "task_info failed")
        return Int(info.phys_footprint)
    }
}

/// Replaces the path of the home folder with `~`, because it contains the name of the user.
func withoutHomeFolder(_ text: String, home: String = NSHomeDirectory()) -> String {
    [home, home.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? home].reduce(text) { text, home in
        // Not the start of a longer name: /Users/ann is not a part of /Users/anna.
        text.replacingOccurrences(
            of: NSRegularExpression.escapedPattern(for: home) + "(?![\\p{L}\\p{N}_-])", with: "~", options: .regularExpression)
    }
}
