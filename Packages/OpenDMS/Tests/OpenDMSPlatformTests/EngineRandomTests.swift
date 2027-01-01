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

/// With `OPENDMS_SEEDS=100`, 100 other runs at the priority of the app. Not in the normal tests, where hundreds
/// of others would go first.
private let more = ProcessInfo.processInfo.environment["OPENDMS_SEEDS"].flatMap(Int.init)

/// As an app saves into the same file. Coordinated, so that it does not write into a file that is just moved.
private func edit(_ file: URL, _ text: String) throws -> String? {
    var old: String?, problem: NSError?
    NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &problem) { file in
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return }
        do { try Data(text.utf8).write(to: file); old = content } catch {}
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
    var numbers = Numbers(state: UInt64(seed) + (more == nil ? 0 : 1000))
    let recognizer = PlainTextRecognizer { _, _ in try await Task.sleep(for: .milliseconds(4)) }, model = ModelStub { _ in
        try await Task.sleep(for: .milliseconds(4))
        return letterAnswer()
    }
    let parts = library.parts(recognizer: recognizer, model: model, time: time)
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
    var replaced: Set<String> = []
    for _ in 1...400 {
        switch number(0...22) {
        case 0...4:
            let name = "_Inbox/Scan \(number(1...9)).pdf"
            if !exists(library.url.appending(path: name)) { try library.addFile(name, newText()) }
        case 5...6: if let file = aFile() { try? library.moveByHand("_Inbox/\(file)", to: "_Inbox/Scan \(number(10...19)).pdf") }
        case 7:
            guard let file = aFile().map({ library.inbox.appending(path: $0) }), let old = try? String(contentsOf: file, encoding: .utf8)
            else { continue }
            replaced.insert(old)
            try Data(newText().utf8).write(to: file, options: .atomic)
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
        case 16...17:
            guard let file = aFile() else { continue }
            let text = newText()
            if let old = try edit(library.inbox.appending(path: file), text) { replaced.insert(old) } else { contents.remove(text) }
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
    var alone = 0
    for document in documents {
        let file = try #require(library.roots.url(for: document.location, folders: folders))
        let text = try? String(contentsOf: file, encoding: .utf8)
        #expect(text != nil || document.state == .review, "\(document.state) without a file")
        // The user can have undone it and filed the document again, with another content.
        let moves = try library.store.journal(for: document.id).filter { $0.state == .done }
        guard document.state == .filed, moves.max(by: { $0.sequence < $1.sequence })?.trigger == .automatic else { continue }
        alone += 1
        #expect(try library.store.text(of: document.id).map(\.text) == [text])
    }
    #expect(alone > 0)
    #expect(!documents.contains { $0.state == .pending || $0.state == .waitingForICloud })
    let known = Set(documents.map(\.location))
    #expect(files.allSatisfy { !$0.hasPrefix("_Inbox/") || known.contains(.inbox(name: String($0.dropFirst(7)))) })
    #expect(try library.store.plannedEntries().isEmpty)
    await engine.stop()
}
