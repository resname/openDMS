import Foundation

public enum AddressError: Error, Equatable {
    case notLocal
}

/// Which servers may receive document text: this Mac and computers of the own network.
///
/// Names are never resolved, so only an address that is local by its form is accepted.
/// Whatever is written in an unusual way is refused, because parsers disagree about it.
public enum LocalAddressRule {
    public static func allows(_ url: URL) -> Bool {
        // The whole address is matched here instead of asking `URL` for the host, so that
        // the authority can hold nothing but a host and a port: no user name, no percent
        // encoding, no zone ID.
        let pattern = /(?i:https?):\/\/(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.\-]+)(?::([0-9]{1,5}))?(?:[\/?#].*)?/
        guard let match = url.absoluteString.wholeMatch(of: pattern) else { return false }
        if let port = match.2, !(1...65535).contains(Int(port) ?? 0) { return false }
        let host = match.1.lowercased()
        if host.hasPrefix("[") { return isLocalIPv6(String(host.dropFirst().dropLast())) }
        return host == "localhost" || isLocalIPv4(host) || isMulticastName(host)
    }

    /// Ollama runs a model whose tag is `cloud` or ends in `-cloud` on its own servers.
    /// It reads past white space, so a name with white space or a control character is
    /// taken for one too.
    public static func isCloudModel(_ name: String) -> Bool {
        let unclear = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        if name.unicodeScalars.contains(where: unclear.contains) { return true }
        var name = name.lowercased()
        if name.hasSuffix(":latest") { name.removeLast(":latest".count) }
        return name.hasSuffix(":cloud") || name.hasSuffix("-cloud")
    }

    /// Loopback, the private ranges and link-local, written as four plain decimal numbers.
    private static func isLocalIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        // A leading zero means octal to some parsers.
        let numbers = parts.compactMap { part in UInt8(part).flatMap { String($0) == part ? $0 : nil } }
        guard parts.count == 4, numbers.count == 4 else { return false }
        return switch (numbers[0], numbers[1]) {
        case (127, _), (10, _), (192, 168), (169, 254), (172, 16...31): true
        default: false
        }
    }

    /// Loopback, unique local (`fc00::/7`) and link-local (`fe80::/10`). An IPv4 address
    /// inside an IPv6 address is none of these.
    private static func isLocalIPv6(_ host: String) -> Bool {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
        return isLoopback || bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
    }

    /// A name of the own network, such as `studio.local`. Any device in that network can
    /// answer for it.
    private static func isMulticastName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && labels.last == "local" && !labels.contains("")
    }
}
