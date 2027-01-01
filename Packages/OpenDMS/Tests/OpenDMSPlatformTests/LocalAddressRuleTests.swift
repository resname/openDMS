import Foundation
import OpenDMSPlatform
import Testing

private func allows(_ address: String) -> Bool {
    guard let url = URL(string: address) else { return false }
    return LocalAddressRule.allows(url)
}

@Test(arguments: [
    "localhost", "127.0.0.1", "[::1]", "10.0.0.5", "172.16.0.1", "172.31.255.1", "192.168.1.20",
    "169.254.3.4", "[fe80::1]", "[fd00::1]", "studio.local",
    "127.1.2.3", "[FD00::1]", "[fc00::1]", "[0:0:0:0:0:0:0:1]", "LOCALHOST", "Studio.Local", "mac-mini.local",
])
func allowsAnAddressOfTheOwnNetwork(host: String) {
    for address in ["http://\(host)", "http://\(host):11434", "https://\(host):1234/v1", "HTTP://\(host)/"] {
        #expect(allows(address), "\(address)")
    }
}

@Test(arguments: [
    "172.32.0.1", "172.15.0.1", "8.8.8.8", "192.169.0.1", "11.0.0.1", "169.253.0.1", "ollama.com",
    "localhost.example.com", "192.168.1.20.example.com", "studio", "local", ".local", "studio..local",
    // A trailing dot.
    "localhost.", "studio.local.", "127.0.0.1.", "localhost%2E",
    // Other ways to write IPv4, which some parsers read differently.
    "0.0.0.0", "0", "2130706433", "0x7f.0.0.1", "0x7f000001", "0177.0.0.1", "010.0.0.5", "127.1",
    "192.168.1", "192.168.1.256", "10.0.0.5.6",
    // Percent encoding.
    "%6Cocalhost", "127.0.0.1%2eexample.com", "localhost%00.example.com", "localhost%2F@example.com",
    // IPv6.
    "[::]", "[::2]", "[2001:4860:4860::8888]", "[fec0::1]", "[ff02::1]", "[::ffff:127.0.0.1]",
    "[::ffff:8.8.8.8]", "[::ffff:192.168.1.20]", "[::127.0.0.1]", "[64:ff9b::808:808]",
    "[fe80::1%25en0]", "[fe80::1%en0]", "[::1%25lo0]", "[localhost]", "[127.0.0.1]",
    // User info.
    "localhost@evil.example", "evil.example@localhost", "user:secret@127.0.0.1", "@localhost",
    "127.0.0.1\\@evil.example", "localhost:80@evil.example",
    "", "localhost:", "localhost:0", "localhost:65536", "localhost:http",
])
func refusesEveryOtherAddress(host: String) {
    #expect(!allows("http://\(host)"), "\(host)")
    #expect(!allows("http://\(host)/v1"), "\(host)")
}

@Test(arguments: [
    "ftp://localhost", "file:///tmp/x", "ws://localhost", "localhost", "localhost:11434", "//localhost",
    "/v1/models", "http:localhost", "http:///localhost",
])
func refusesOtherSchemesAndIncompleteAddresses(address: String) {
    #expect(!allows(address))
}

@Test func judgesTheAddressThatARelativeURLStandsFor() throws {
    let remote = try #require(URL(string: "http://example.com"))
    let local = try #require(URL(string: "http://localhost"))
    #expect(!LocalAddressRule.allows(try #require(URL(string: "v1", relativeTo: remote))))
    #expect(!LocalAddressRule.allows(try #require(URL(string: "//example.com/v1", relativeTo: local))))
    #expect(LocalAddressRule.allows(try #require(URL(string: "v1", relativeTo: local))))
}

@Test(arguments: [
    "gpt-oss:120b-cloud", "qwen3.5:cloud", "QWEN3.5:CLOUD", "glm-4.6:cloud ", "library/kimi:1t-Cloud",
    "gpt-oss-cloud", "qwen3.5:cloud:latest", "gpt-oss-cloud:latest",
    // Ollama reads past white space, so no name with it or with a control character is trusted.
    "qwen3.5: cloud", "qwen3.5 :4b", " qwen3.5:4b", "qwen3.5:4b\n", "qwen3.5:\tcloud", "qwen3.5:\u{A0}cloud",
    "qwen3.5:cloud\u{0}", "qwen3.5:\u{200B}cloud",
])
func refusesACloudOrUnclearModelName(name: String) {
    #expect(LocalAddressRule.isCloudModel(name))
}

@Test(arguments: ["qwen3.5:4b", "qwen3.5", "llama3:latest", "cloud-ocr:7b", "qwen/qwen3.5-4b"])
func keepsALocalModel(name: String) {
    #expect(!LocalAddressRule.isCloudModel(name))
}
