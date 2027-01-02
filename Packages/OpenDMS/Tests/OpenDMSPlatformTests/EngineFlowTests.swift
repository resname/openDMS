import Foundation
@testable import OpenDMSCore
import OpenDMSSamples
import Synchronization
import Testing
@testable import OpenDMSPlatform

/// Everything is real but the answer of the model: folders, file events, the database, PDFKit, Vision and
/// the clocks. A scan without a text layer gets into the inbox while the engine runs.
///
/// The limit includes waiting for other tests that use Vision.
@Test(.usesVision, .timeLimit(.minutes(15)))
func filesAScanWithAllRealParts() async throws {
    let library = try TestLibrary(), store = library.store, files = CoordinatedFileStore(), renderer = SampleRenderer()
    try await library.confirmLetters(2)
    let filer = Filer(files: files, store: store, roots: library.roots, clock: { Date() })
    let monitor = MachineMonitor()
    // Otherwise the result would depend on the battery of this Mac.
    let conditions = MachineConditions(lowPowerMode: false, isHot: false)
    let priorities = Mutex<[TaskPriority?]>([])
    let model = ModelStub { _ in
        priorities.withLock { $0.append(Task.basePriority) }
        return letterAnswer()
    }
    let engine = Engine(EngineParts(
        store: store, files: files, roots: library.roots, filer: filer, recognizer: VisionTextRecognizer(),
        classifier: model, probe: DocumentProbe(),
        watcher: FileEventWatcher(inbox: library.inbox),
        settings: { EngineSettings(filingAlone: .on) }, conditions: { conditions }, lowMemory: { monitor.lowMemory },
        log: EngineLog.write))
    let changes = engine.changes
    await engine.start()
    while await !engine.isResting { try await Task.sleep(for: .milliseconds(50)) }

    let text = """
        Musterhaus Versicherung AG, Postfach 10 20 30, 50667 Köln
        Frau Erika Mustermann, Gänseblümchenweg 7, 53113 Bonn
        Köln, 14. März 2026
        Beitragsrechnung für das Jahr 2025
        für Ihre Hausratversicherung berechnen wir Ihnen einen Jahresbeitrag in Höhe von 128,47 EUR.
        """
    // Like a scanner that saves under the final name at once.
    try renderer.pdf([text], quality: .clean, textLayer: nil)
        .write(to: library.inbox.appending(path: "Scan 1.pdf"), options: .withoutOverwriting)
    let before = library.checksums()
    var found: Document?
    for await _ in changes {
        found = try store.documents(in: [.filed, .review]).first { $0.originalName == "Scan 1.pdf" }
        if found != nil { break }
    }
    await engine.stop()

    let document = try #require(found)
    #expect(library.checksums() == before)
    #expect(try store.text(of: document.id).map(\.source) == [.ocr])
    #expect(try store.text(of: document.id).first?.text.contains("Musterhaus") == true)
    #expect(document.metadata?.title == "Beitragsrechnung")
    try library.expectConsistentIndex(store, [document.id])
    // All other tests give the engine more.
    #expect(priorities.withLock { $0 } == [.utility], "The app must not slow down the work of the user.")
    // Whether a page counts as complete is measured elsewhere.
    if document.reasons != [.textIncomplete] {
        #expect(document.location == .folder(library.a.id, path: letterName) && document.reasons == [])
        #expect(try store.journal(for: document.id).map(\.trigger) == [.automatic])
    }
}
