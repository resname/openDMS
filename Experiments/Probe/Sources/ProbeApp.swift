import AppKit
import SwiftUI

@main
enum Launcher {
    static let launchedAt = Date()
    /// Set if macOS may download files without being asked. Then nothing is watched.
    static let policyProblem = FolderReader.switchOffAutomaticDownloads()

    @MainActor
    static func main() {
        // Before anything else, so no file access can come earlier.
        _ = policyProblem
        _ = launchedAt
        ProbeApp.main()
    }
}

struct ProbeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Probe", id: "main") {
            ProbeWindow(model: delegate.model)
        }
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = ProbeModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
    }

    /// A probe without a window would be easy to mistake for a closed one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.close()
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task {
            // Quit anyway if a file operation hangs. Everything up to then is saved.
            try? await Task.sleep(for: .seconds(5))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
