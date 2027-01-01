import CryptoKit
import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// The same numbers for the same seed.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var number = state
        number = (number ^ (number >> 30)) &* 0xBF58_476D_1CE4_E5B9
        number = (number ^ (number >> 27)) &* 0x94D0_49BB_1331_11EB
        return number ^ (number >> 31)
    }
}

/// With `OPENDMS_SEEDS=40`, the seeds 1 to 40 at the priority of the app. Not in the normal tests, where hundreds
/// of others would go first.
private let more = ProcessInfo.processInfo.environment["OPENDMS_SEEDS"].flatMap(Int.init)

/// As an app saves into the same file, or into a new one in its place. Coordinated, so that it does not write
/// into a file that is just moved, or bring back one that is gone already.
///
/// - Returns: The old content, and where the file was. Whoever waits for a move gets the new place, and then
///   edits a letter that is filed already. `nil` if nothing was written.
private func edit(_ file: URL, _ text: String, intoNewFile: Bool = false) -> (old: String, folder: String)? {
    var old: (String, String)?, problem: NSError?
    NSFileCoordinator().coordinate(writingItemAt: file, options: intoNewFile ? .forReplacing : [], error: &problem) { file in
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return }
        do {
            try Data(text.utf8).write(to: file, options: intoNewFile ? .atomic : [])
            old = (content, file.deletingLastPathComponent().lastPathComponent)
        } catch {}
    }
    return old
}

/// The user, other apps and the engine do something at the same time. Whatever happens: every content is there
/// exactly once, every file belongs to a document, and nothing was filed alone with another content than the one
/// that was read.
@Test(.serialized, arguments: 1...(more ?? 3))
func losesNothingInRandomSteps(seed: Int) async throws {
    let library = try TestLibrary(), time = TestTime(), disk = FileManager.default
    try await library.confirmLetters(2)
    var numbers = Numbers(state: UInt64(seed))
    let recognizer = PlainTextRecognizer { _, _ in try await Task.sleep(for: .milliseconds(4)) }, model = ModelStub { _ in
        try await Task.sleep(for: .milliseconds(4))
        return letterAnswer()
    }
    // At the end it would be too late: the comparison reads the text again after every change.
    let alone = Mutex(0), store = library.store
    let parts = library.parts(recognizer: recognizer, model: model, time: time, fault: { point in
        guard point == .afterPlanned else { return }
        do {
            for entry in try store.plannedEntries() where entry.trigger == .automatic {
                let id = try #require(entry.documentID), read = try store.text(of: id).map(\.text).joined()
                let sha256 = SHA256.hash(data: Data(read.utf8)).map { String(format: "%02x", $0) }.joined()
                #expect(sha256 == entry.sha256, "filed with another content than was read")
                alone.withLock { $0 += 1 }
            }
        } catch { Issue.record(error) }
    })
    let scene = EngineScene(library, parts, time, priority: more == nil ? .medium : .utility), engine = scene.engine
    let undo = UndoService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
    await engine.start()

    var contents: Set<String> = []
    func newText() -> String {
        let text = letter(contents.count + 1)
        contents.insert(text)
        return text
    }
    func aFile() -> String? {
        ((try? disk.contentsOfDirectory(atPath: library.inbox.path(percentEncoded: false))) ?? [])
            .filter { $0.hasSuffix(".pdf") }.sorted().randomElement(using: &numbers)
    }
    func number(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &numbers) }
    var replaced: Set<String> = [], newFilesAfterTheMove: Set<String> = []
    for _ in 1...400 {
        switch number(0...22) {
        case 0...4:
            let name = "_Inbox/Scan \(number(1...9)).pdf"
            if !exists(library.url.appending(path: name)) { try library.addFile(name, newText()) }
        case 5...6: if let file = aFile() { try? library.moveByHand("_Inbox/\(file)", to: "_Inbox/Scan \(number(10...19)).pdf") }
        case 8: if let file = aFile() { try? library.moveByHand("_Inbox/\(file)", to: "B/hand \(UUID()).pdf") }
        case 9:
            await engine.stop()
            await engine.start()
        case 10: await engine.processNow()
        case 11: await engine.setClassifier(model)
        case 12:
            let filed = try library.store.documents(in: [.filed]).filter { !$0.originalName.hasPrefix("confirmed") }
            if let document = filed.randomElement(using: &numbers), let move = try undo.undoableEntry(for: document.id) {
                _ = try? await undo.undo(move.id)
            }
        case 13:
            guard let document = try library.store.documents(in: [.review]).randomElement(using: &numbers) else { continue }
            _ = try? await parts.filer.move(document.id, to: library.b.id, subfolder: nil, name: "user.pdf", kind: .filing, trigger: .user)
        case 14: await engine.triggered(.fileEvent)
        case 15: await engine.storeChanged()
        case let step where [7, 16, 17].contains(step):
            guard let file = aFile() else { continue }
            let text = newText()
            guard let (old, folder) = edit(library.inbox.appending(path: file), text, intoNewFile: step == 7) else {
                contents.remove(text)
                continue
            }
            replaced.insert(old)
            if folder != "_Inbox", step == 7 { newFilesAfterTheMove.insert(text) }
        default: time.advance(by: Double(number(1...20)))
        }
        if Bool.random(using: &numbers) { try await Task.sleep(for: .milliseconds(number(0...6))) }
    }
    try await scene.rest()
    for _ in 1...20 {
        try await scene.look()
        try await scene.advance(by: 60)
    }

    let files = library.paths().filter { !$0.contains("confirmed") && $0.hasSuffix(".pdf") }
    let texts = try files.map { try String(contentsOf: library.url.appending(path: $0), encoding: .utf8) }
    #expect(texts.sorted() == contents.subtracting(replaced).sorted())
    let documents = try library.store.documents(in: Set(DocumentState.allCases).subtracting([.missing]))
        .filter { !$0.originalName.hasPrefix("confirmed") }
    let folders = try library.store.folders()
    for document in documents {
        let file = try #require(library.roots.url(for: document.location, folders: folders))
        let text = try? String(contentsOf: file, encoding: .utf8)
        #expect(text != nil || document.state == .review, "\(document.state) without a file")
    }
    #expect(alone.withLock { $0 } > 0)
    #expect(!documents.contains { $0.state == .pending || $0.state == .waitingForICloud })
    let known = Set(documents.map(\.location))
    #expect(files.allSatisfy { !$0.hasPrefix("_Inbox/") || known.contains(.inbox(name: String($0.dropFirst(7)))) })
    #expect(try library.store.plannedEntries().isEmpty)

    // The comparison finds out what the user has edited in the library. Only if another app has saved a new file
    // in the place of the old one, it can be unable to say whose file that is. Then it has to say so.
    for _ in 1...2 { try await scene.advance(by: 60 * 60) }
    let unchecked = await engine.uncheckedDocuments
    for document in try library.store.documents(in: [.filed]) {
        let file = try #require(library.roots.url(for: document.location, folders: folders))
        let text = try String(contentsOf: file, encoding: .utf8)
        if unchecked.contains(document.id) {
            #expect(newFilesAfterTheMove.contains(text), "unchecked without a reason")
        } else {
            #expect(try library.store.text(of: document.id).map(\.text) == [text])
        }
    }
    await engine.stop()
}
