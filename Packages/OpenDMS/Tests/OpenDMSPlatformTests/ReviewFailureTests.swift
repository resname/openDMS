import Foundation
@testable import OpenDMSCore
import Synchronization
import Testing
@testable import OpenDMSPlatform

enum BrokenPart: CaseIterable, Sendable {
    case files
    /// The same, but the call has had its effect.
    case filesAfterwards
    case store
    /// The app ends at this call to the files or to the store.
    case everything
}

enum UserAction: CaseIterable, Sendable { case confirm, correct }

/// Whatever fails, and whenever: no document is lost, none is there twice, the user can simply do it
/// again, and everything can be undone.
@Test(.serialized, arguments: UserAction.allCases, BrokenPart.allCases)
func losesNoDecisionIfAnyCallFails(action: UserAction, part: BrokenPart) async throws {
    let errors: [FileStoreError] = part == .files ? [.other(EIO), .notFound, .notLocal] : [.other(EIO)]
    for error in errors {
        var number = 0, wasReached = true
        while wasReached {
            wasReached = try await withThrowingTaskGroup(of: Bool.self) { group in
                for offset in 1...6 { group.addTask { [number] in try await run(action, failing: number + offset, part, error) } }
                return try await group.reduce(true) { $0 && $1 }
            }
            number += 6
            try #require(number < 200)
        }
        // Less would mean that the hook does not see the calls.
        #expect(number > 15)
    }
}

/// - Returns: Whether the call with this number was reached.
private func run(_ action: UserAction, failing number: Int, _ part: BrokenPart, _ error: FileStoreError) async throws -> Bool {
    let library = try TestLibrary(), desk = ReviewDesk(library), id = try await desk.scan(), before = library.checksums()
    let wanted = letterMetadata(sender: "Nordlicht"), name = "2026-03-14 Nordlicht – Beitragsrechnung.pdf"
    if action == .correct { try await desk.confirm(id) }
    func decide(_ desk: ReviewDesk) async throws -> Document {
        switch action {
        case .confirm: try await desk.review.confirm(id, Confirmation(folder: .new(name: "Auto"), metadata: wanted))
        case .correct: try await desk.correct(id, in: library.b, wanted)
        }
    }

    let power = Power(calls: part == .everything ? number - 1 : .max), wasReached = Mutex(false)
    let filesPower = part == .everything ? power : Power()
    if part == .store { power.failOnce(at: number, with: StoreError.noSpace) }
    let check = { @Sendable (call: HookedFiles.Call) in
        guard call.number == number else { return }
        wasReached.withLock { $0 = true }
        throw error
    }
    let files: any FileStore = switch part {
    case .files: HookedFiles(library.files, before: check)
    case .filesAfterwards: HookedFiles(library.files, after: check)
    case .store, .everything: PoweredFiles(base: library.files, power: filesPower)
    }
    let result = try? await decide(ReviewDesk(library, files: files, store: PoweredStore(base: library.store, power: power)))
    let comment: Comment = "\(action), \(part), \(error), call \(number)"
    #expect(library.checksums() == before, comment)
    let between = try desk.document(id)
    #expect([.review, .filed].contains(between.state), comment)
    if let result { #expect(result == between, comment) }
    // A decision counts only if the file is where it says.
    let counting = try desk.store.confirmedFilings().map(\.sender)
    if between.metadata != wanted { #expect(!counting.contains("Nordlicht"), comment) }

    _ = try await library.services().recovery.run()
    let filed = try await decide(desk)
    guard case .folder(let folder, name) = filed.location else { Issue.record(comment); return false }
    #expect(try desk.store.folders().first { $0.id == folder }?.path == (action == .confirm ? "Auto" : "B"), comment)
    #expect(filed.metadata == wanted && filed.state == .filed && filed.reasons.isEmpty, comment)
    #expect(try desk.store.confirmedFilings().map(\.sender) == ["Nordlicht"], comment)
    #expect(library.checksums() == before, comment)
    try library.expectConsistentIndex(library.store, [id])

    for _ in 1...(action == .confirm ? 1 : 2) { _ = try await desk.undoNewest(id) }
    #expect(library.paths() == ["_Inbox/Scan 1.pdf"] && library.checksums() == before, comment)
    return wasReached.withLock { $0 } || power.hasFailedOnce || !power.isOn
}
