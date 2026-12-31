import AppKit
import Observation

@MainActor @Observable
final class ProbeModel {
    enum Access: Equatable {
        case noFolder
        case granted(String)
        case lost(String)
    }

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    private(set) var access = Access.noFolder
    private(set) var snapshot = Snapshot()
    private(set) var message: String?

    private let store = RunStore.standard()
    private let engine: ProbeEngine
    private var folder: URL?
    /// Keeps macOS from slowing the probe down while its window is hidden. The Mac may still sleep.
    private let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching the test folder"
    )
    private static let bookmarkKey = "folderBookmark"

    init() {
        let (snapshots, continuation) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
        engine = ProbeEngine(store: store, version: version) { continuation.yield($0) }
        Task { [weak self] in
            for await snapshot in snapshots { self?.snapshot = snapshot }
        }
    }

    // MARK: Launch and quit

    func start() {
        observeSleepAndWake()
        Task {
            await engine.load(launchedAt: Launcher.launchedAt)
            if let problem = Launcher.policyProblem {
                message = "Automatic downloads could not be switched off (\(problem)). Nothing is watched."
                return
            }
            await restoreFolder()
        }
    }

    func close() async {
        await engine.close(at: Date())
    }

    private func restoreFolder() async {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "--folder"), arguments.indices.contains(flag + 1) {
            let folder = URL(filePath: arguments[flag + 1], directoryHint: .isDirectory)
            return await watch(folder, since: Launcher.launchedAt, access: "Test folder from launch argument")
        }
        #endif
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        do {
            var isStale = false
            let folder = try URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                bookmarkDataIsStale: &isStale
            )
            guard folder.startAccessingSecurityScopedResource() else {
                return await loseAccess("macOS refused the saved permission")
            }
            if isStale { try? saveBookmark(for: folder) }
            await watch(folder, since: Launcher.launchedAt, access: "Access restored")
        } catch {
            await loseAccess(FolderReader.code(of: error))
        }
    }

    // MARK: Buttons

    func chooseFolder() {
        guard Launcher.policyProblem == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose the test folder in iCloud Drive."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task {
            do {
                if try await engine.belongsToOtherRun(folder),
                   !confirmNewRun("This is a different folder than before. Choosing it starts a new run.") { return }
                try saveBookmark(for: folder)
                await watch(folder, since: Date(), access: "Access granted")
            } catch {
                message = "This folder cannot be used: \(FolderReader.code(of: error))"
            }
        }
    }

    func startNewRun() {
        guard confirmNewRun("All counts start at zero. Files that are in the folder now are not counted.") else { return }
        Task { await engine.startNewRun() }
    }

    func saveLog() {
        Task {
            guard let report = await engine.report() else { return }
            do {
                let url = try store.saveLog(report.text, run: report.run, at: Date())
                NSWorkspace.shared.activateFileViewerSelecting([url])
                message = "Saved as \(url.lastPathComponent)"
            } catch {
                message = "The log could not be saved: \(FolderReader.code(of: error))"
            }
        }
    }

    func copySummary() {
        NSPasteboard.general.clearContents()
        message = NSPasteboard.general.setString(snapshot.summary, forType: .string)
            ? "Summary copied" : "The summary could not be copied."
    }

    private func confirmNewRun(_ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Start a new run?"
        alert.informativeText = text + " The earlier observations stay saved."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Start New Run")
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: Helpers

    /// `access` is only shown once the folder could really be listed.
    private func watch(_ newFolder: URL, since time: Date, access text: String) async {
        do {
            let isInCloud = try? newFolder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem
            let place = isInCloud == true ? "folder is in iCloud Drive" : "folder is NOT in iCloud Drive"
            try await engine.watch(newFolder, since: time, access: "\(text), \(place)")
            if folder != newFolder { folder?.stopAccessingSecurityScopedResource() }
            folder = newFolder
            access = .granted("\(text) (\(place))")
        } catch {
            await loseAccess(FolderReader.code(of: error))
        }
    }

    private func loseAccess(_ reason: String) async {
        access = .lost(reason)
        await engine.noteAccessLost(reason)
    }

    private func saveBookmark(for folder: URL) throws {
        let bookmark = try folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
    }

    private func observeSleepAndWake() {
        let engine = engine
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            let time = Date()
            engine.post { $0.macFallsAsleep(at: time) }
        }
        let wake: @Sendable (Notification) -> Void = { _ in
            let time = Date()
            engine.post { $0.macWakesUp(at: time) }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: nil, using: wake)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil, using: wake
        )
    }
}
