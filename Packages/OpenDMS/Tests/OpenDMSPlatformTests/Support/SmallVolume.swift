import Foundation

/// A volume of 1 MB in a disk image, for tests that fill it up.
struct SmallVolume {
    struct Failure: Error { let arguments: [String] }

    let url: URL
    private let folder = URL.temporaryDirectory.appending(path: "SmallVolume-\(UUID().uuidString)")
    private var filler: URL { url.appending(path: "filler") }

    init() throws {
        url = folder.appending(path: "mounted")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let image = folder.appending(path: "image.dmg").path(percentEncoded: false)
        try Self.hdiutil(["create", "-size", "1m", "-fs", "HFS+", "-volname", "SmallVolume", image])
        try Self.hdiutil(["attach", image, "-nobrowse", "-mountpoint", url.path(percentEncoded: false)])
    }

    func fill(leaving free: Int) throws {
        let now = try FileManager.default.attributesOfFileSystem(forPath: url.path(percentEncoded: false))[.systemFreeSize]
        try Data(count: max(0, (now as? Int ?? 0) - free)).write(to: filler)
    }

    func makeRoom() throws {
        try FileManager.default.removeItem(at: filler)
    }

    func eject() {
        try? Self.hdiutil(["detach", url.path(percentEncoded: false), "-force"])
        try? FileManager.default.removeItem(at: folder)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments + ["-quiet"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(arguments: arguments) }
    }
}
