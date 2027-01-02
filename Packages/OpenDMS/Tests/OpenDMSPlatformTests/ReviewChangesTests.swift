import CryptoKit
import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// Plays the user, who decides about documents in the app and moves, exchanges and edits files in Finder.
///
/// Every file says whose it is, and all have the same size: "doc 03 rev 0007".
private final class Game {
    let library = try! TestLibrary()
    let desk: ReviewDesk
    var random: SeededNumbers
    var log: [String] = []
    private var ids: [DocumentID] = [], revision = 0

    init(seed: Int) async throws {
        desk = ReviewDesk(library)
        random = SeededNumbers(state: UInt64(seed) &* 104_729 &+ 7)
        for _ in 0..<8 { _ = random.next() }
        for path in ["A/N", "Free"] { try library.addFolder(path) }
        for number in 0..<6 {
            let text = newText(number), id = try await library.addDocument(at: .inbox(name: "Scan \(number).pdf"), content: text)
            ids.append(id)
            try desk.change(id) { $0.metadata = letterMetadata(title: "T\(number)") }
            try desk.store.saveText([PageText(page: 1, text: text, source: .ocr)], for: id)
            if number < 5 { try await desk.confirm(id, in: number % 2 == 0 ? library.a : library.b, letterMetadata(title: "T\(number)")) }
        }
    }

    private func newText(_ number: Int) -> String {
        revision += 1
        return String(format: "doc %02d rev %04d", number, revision)
    }
    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private func owner(_ url: URL) -> Int? { Int(text(url).dropFirst(4).prefix(2)) }
    private func sha256(_ url: URL) -> String {
        SHA256.hash(data: Data(text(url).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func url(_ document: Document) throws -> URL? {
        library.roots.url(for: document.location, folders: try desk.store.folders())
    }
    private func pick<Value>(_ values: [Value]) -> Value? { values.randomElement(using: &random) }

    // MARK: In Finder

    func actInFinder() throws {
        let paths = library.paths().sorted()
        guard let path = pick(paths), case let file = library.url.appending(path: path), let number = owner(file),
              let id = try library.files.entry(at: file)?.fileID, case let document = try desk.document(ids[number])
        else { return }
        // Nobody can recognize a file that has a new ID, new content and another place.
        let hasID = document.fileID == id, hasContent = document.sha256 == sha256(file), isInInbox = path.hasPrefix("_Inbox")
        let place = try url(document)?.path(percentEncoded: false), isInPlace = place == file.path(percentEncoded: false)
        switch Int.random(in: 0..<11, using: &random) {
        case 0..<3 where hasID || hasContent:
            let target = "\(pick(["A", "B", "A/N", "Free"])!)/f\(Int.random(in: 0..<99999, using: &random)).pdf"
            try? library.moveByHand(path, to: target)
            log.append("move \(number) to \(target)")
        case 3..<6 where hasID && hasContent && !isInInbox:
            guard let other = pick(paths), other != path, !other.hasPrefix("_Inbox"),
                  case let otherFile = library.url.appending(path: other), let otherNumber = owner(otherFile),
                  case let otherDocument = try desk.document(ids[otherNumber]), otherDocument.sha256 == sha256(otherFile),
                  otherDocument.fileID == (try library.files.entry(at: otherFile)?.fileID)
            else { return }
            let areNew = [Bool.random(using: &random), Bool.random(using: &random)]
            for (file, isNew) in zip([file, otherFile], areNew) where isNew { try? Data(text(file).utf8).write(to: file, options: .atomic) }
            exchange(file, otherFile)
            log.append("exchange \(number) and \(otherNumber), new IDs \(areNew)")
        case 6..<8 where hasID && !isInInbox:
            // Into the same file, wherever it is by now.
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            try handle.write(contentsOf: Data(newText(number).utf8))
            try handle.close()
            log.append("edit \(number)")
        case 8 where hasID && hasContent && isInPlace && !isInInbox:
            try? Data(newText(number).utf8).write(to: file, options: .atomic)
            log.append("save \(number)")
        case 9 where hasID && hasContent && !isInInbox:
            try? Data(text(file).utf8).write(to: file, options: .atomic)
            log.append("renew \(number)")
        case 10:
            let date = Date(timeIntervalSince1970: Double(Int.random(in: 1...1_600_000_000, using: &random)))
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
            log.append("touch \(number)")
        default: break
        }
    }

    /// The app can move one of them at the same time. Then the other one gets a free name.
    private func exchange(_ one: URL, _ other: URL) {
        let manager = FileManager.default, between = library.root.appending(path: "between")
        guard (try? manager.moveItem(at: one, to: between)) != nil else { return }
        if (try? manager.moveItem(at: other, to: one)) != nil, (try? manager.moveItem(at: between, to: other)) != nil { return }
        try! manager.moveItem(at: between, to: library.url.appending(path: "Free/\(UUID()).pdf"))
    }

    // MARK: In the app

    func decide() async throws {
        let number = Int.random(in: 0..<ids.count, using: &random), id = ids[number], folder = pick([library.a, library.b])!
        let metadata = letterMetadata(title: "T\(number)\(pick(["", " x", " y"])!)", tags: [pick(["a", "b"])!])
        let action = pick(["confirm", "correct", "correct", "undo", "undo", "leave", "move"])!
        do {
            switch action {
            case "confirm": try await desk.confirm(id, in: folder, metadata)
            case "correct": try await desk.correct(id, in: folder, metadata)
            case "leave": try await desk.review.leaveInInbox(id)
            case "undo":
                guard try desk.undo.undoableEntry(for: id) != nil else { return }
                _ = try await desk.undoNewest(id)
            default:
                guard try !desk.document(id).location.isInInbox else { return }
                _ = try await desk.parts.filer.move(
                    id, to: folder.id, subfolder: nil, name: "m.pdf", kind: .correction, trigger: .user)
            }
            log.append("\(action) \(number)")
        } catch is FilingError, is ReviewError {
            log.append("\(action) \(number) refused")
        }
    }

    // MARK: Checking

    func check() async throws {
        let librarian = desk.librarian
        for _ in 1...2 {
            _ = try await library.services().recovery.run()
            _ = try await librarian.compare()
            var last: DocumentID?
            repeat { last = try await librarian.readTexts(after: last, atMost: 9).last } while last != nil
        }
        let unchecked = try await librarian.compare().unchecked
        #expect(try library.paths().count == ids.count && desk.store.plannedEntries().isEmpty, "\(log)")
        for (number, id) in ids.enumerated() where !unchecked.contains(id) {
            let document = try desk.document(id), file = try #require(try url(document))
            if document.location.isInInbox {
                // Only a scan looks there.
                #expect(owner(file) == nil || owner(file) == number, "\(number) has the file of another: \(log)")
                continue
            }
            #expect(document.state != .missing && owner(file) == number, "\(number) is not at \(document.location): \(log)")
            #expect(document.sha256 == sha256(file), "old checksum of \(number): \(log)")
            #expect(try desk.store.text(of: id).map(\.text) == [text(file)], "old text of \(number): \(log)")
            let entry = try library.files.entry(at: file)
            #expect(entry?.fileID == document.fileID && entry?.modified == document.modified, "\(number): \(log)")
        }
    }
}

/// Whatever the user decides between changes in Finder, no document gets the file or the text of another one.
@Test(arguments: 0..<12) func decisionsBetweenRandomChangesInFinder(seed: Int) async throws {
    let game = try await Game(seed: seed)
    for _ in 0..<40 {
        switch Int.random(in: 0..<10, using: &game.random) {
        case 0..<5: try game.actInFinder()
        case 5..<9: try await game.decide()
        default:
            _ = try await game.desk.librarian.compare()
            game.log.append("compare")
        }
    }
    try await game.check()
}

/// The same while the app compares and reads texts. One after the other, because each keeps the Mac busy.
@Test(.serialized, arguments: 1000..<1004) func decisionsDuringRandomChangesInFinder(seed: Int) async throws {
    let game = try await Game(seed: seed), librarian = game.desk.librarian, isDone = Mutex(false)
    let background = Task.detached {
        while !isDone.withLock({ $0 }) {
            _ = try? await librarian.compare()
            _ = try? await librarian.readTexts(after: nil, atMost: 2)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    defer { isDone.withLock { $0 = true } }
    for _ in 0..<50 {
        if Bool.random(using: &game.random) { try game.actInFinder() } else { try await game.decide() }
        try await Task.sleep(for: .milliseconds(Int.random(in: 0...6, using: &game.random)))
    }
    isDone.withLock { $0 = true }
    try await background.value
    try await game.check()
}
