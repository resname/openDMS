import Darwin

/// The time between two starts of the Mac. Sleep does not end it.
public enum BootSession {
    /// The ID that the system gave this session. `nil` if it does not say.
    public static func current() -> String? {
        let name = "kern.bootsessionuuid"
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var text = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &text, &size, nil, 0) == 0 else { return nil }
        let id = String(decoding: text.prefix(size).prefix { $0 != 0 }, as: UTF8.self)
        return id.isEmpty ? nil : id
    }
}
