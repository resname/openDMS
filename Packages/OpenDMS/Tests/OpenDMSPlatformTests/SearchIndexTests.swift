import Foundation
import GRDB
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

/// Saves a document with this text on its pages and returns its ID.
private func add(
    _ pages: String..., title: String = "", sender: String? = nil, type: String = "", tags: [String] = [], to store: any Store
) throws -> DocumentID {
    let document = Document(
        id: DocumentID(), state: .review, location: .inbox(name: "Scan.pdf"), originalName: "Scan.pdf", fileID: 1, size: 5,
        sha256: "ab", reasons: [],
        metadata: DocumentMetadata(documentType: type, sender: sender, date: nil, referenceYear: nil, title: title, tags: tags),
        folderID: nil, receivedAt: Date(), filedAt: nil)
    try store.save(document)
    try store.saveText(pages.enumerated().map { PageText(page: $0.offset + 1, text: $0.element, source: .ocr) }, for: document.id)
    return document.id
}

private func marked(_ excerpt: AttributedString) -> [String] {
    excerpt.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(excerpt[$0.range].characters) }
}

private func text(_ excerpt: AttributedString) -> String { String(excerpt.characters) }

@Test(arguments: [
    ("Strasse", "Straße"), ("straße", "Strasse"), ("STRASSE", "STRAẞE"), ("muller", "Müller"), ("Müller", "Mu\u{308}ller"),
    ("mu\u{308}ller", "MÜLLER"), ("hausrat", "Hausratversicherung"), ("hausratvers", "Haus\u{AD}ratversicherung"),
    ("T-Mobile", "T-Mobile"), ("fuß", "Fuß"),
])
func findsWordsInAnySpelling(query: String, word: String) async throws {
    let library = try TestLibrary(), store = library.store
    _ = try add("Etwas ganz anderes", to: store)
    let id = try add("Ein \(word), gefunden", to: store)
    let hits = try await store.search(query, limit: 9)
    #expect(hits.map(\.documentID) == [id])
    let excerpt = try #require(hits.first).excerpt
    #expect(text(excerpt) == "Ein \(word.replacing("\u{AD}", with: "")), gefunden")
    #expect(marked(excerpt).joined(separator: "-") == word.replacing("\u{AD}", with: ""))
}

@Test func findsDocumentsWithAllWords() async throws {
    let library = try TestLibrary(), store = library.store
    let both = try add("Ihr Beitrag", "für das Jahr 2026", to: store)
    _ = try add("Ihr Beitrag für 2025", to: store)
    _ = try add("Rechnung 2026", to: store)
    for query in ["beitrag 2026", "\"beitrag 2026\"", "  2026\nBeitrag "] {
        #expect(try await store.search(query, limit: 9).map(\.documentID) == [both], "\(query)")
    }
    #expect(try await store.search("beitrag", limit: 1).count == 1)
    #expect(try await store.search("beitrag", limit: 0).isEmpty)
    // Only the start of a word, and `T-Mobile` is not just any word with a T.
    #expect(try await store.search("trag", limit: 9).isEmpty)
    #expect(try await store.search("I-Beitrag", limit: 9).isEmpty)
}

@Test(arguments: [
    "", " ", "\"", "\"\"", "*", "-", "^", "AND", "OR NOT", "NEAR(", "beitrag\"", "\"beitrag", "beitrag*", "-beitrag", "beitrag -",
    "text:beitrag", "{text title}: beitrag", "(beitrag", "beitrag + 1", "'; DROP TABLE document; --", "Ⓐ", "😀 beitrag", "\u{0}",
    "bei\u{0}trag", String(Unicode.Scalar(0xFDD0 as UInt32)!), "%_",
])
func anyQueryIsHarmless(query: String) async throws {
    let library = try TestLibrary(), store = library.store
    let id = try add("Beitrag AND text OR NOT NEAR 1", to: store)
    let hits = try await store.search(query, limit: 9)
    #expect(hits.isEmpty || hits.map(\.documentID) == [id])
    if ["beitrag\"", "\"beitrag", "beitrag*", "-beitrag", "beitrag -", "(beitrag", "beitrag + 1", "AND", "OR NOT", "😀 beitrag"]
        .contains(query) { #expect(hits.count == 1) }
}

@Test func findsTitleSenderTypeAndTags() async throws {
    let library = try TestLibrary(), store = library.store
    let inText = try add("Musterhaus, Beitragsrechnung, Mahnung, Fahrrad, Garten", to: store)
    let id = try add(
        "Text", title: "Beitragsrechnung", sender: "Musterhaus Versicherung AG", type: "Mahnung", tags: ["Fahrrad", "Garten"],
        to: store)
    for word in ["beitragsrechnung", "musterhaus", "mahnung", "fahrrad", "garten"] {
        let hits = try await store.search(word, limit: 9)
        // What the document is about counts more than what it mentions.
        #expect(hits.map(\.documentID) == [id, inText], "\(word)")
        #expect(marked(try #require(hits.first).excerpt).map { $0.lowercased() } == [word])
    }
    // The words can be in different fields.
    #expect(try await store.search("musterhaus text", limit: 9).map(\.documentID) == [id])
}

@Test func showsOnlyThePartThatWasFound() async throws {
    let library = try TestLibrary(), store = library.store
    let filler = Array(repeating: "Wort", count: 200).joined(separator: " ")
    _ = try add("\(filler)\n\nDie Straße\n und der Beitrag \(filler)", to: store)
    let excerpt = try #require(try await store.search("beitrag strasse", limit: 1).first).excerpt
    #expect(text(excerpt).contains("Die Straße und der Beitrag Wort") && text(excerpt).count <= 152)
    #expect(text(excerpt).hasPrefix("…Wort") && text(excerpt).hasSuffix("Wort…"))
    #expect(marked(excerpt) == ["Straße", "Beitrag"])
}

/// The words can be far apart. Then the best place is where most of them are.
@Test func showsThePlaceWithMostWords() async throws {
    let library = try TestLibrary(), store = library.store
    let filler = Array(repeating: "Wort", count: 200).joined(separator: " ")
    _ = try add("Beitrag \(filler) Straße \(filler)", "Beitrag für die Straße \(filler) Garten", to: store)
    let excerpt = try #require(try await store.search("strasse beitrag garten", limit: 1).first).excerpt
    #expect(marked(excerpt) == ["Beitrag", "Straße"])
}

@Test func excerptsAreShortAndCleanInAnyText() async throws {
    let library = try TestLibrary(), store = library.store, reserved = String(Unicode.Scalar(0xFDD0 as UInt32)!)
    _ = try add("a\(reserved)b Beitrag \(reserved) \u{0}\u{1} Ende", to: store)
    #expect(marked(try #require(try await store.search("beitrag", limit: 1).first).excerpt) == ["Beitrag"])
    // One word without an end, and one letter with thousands of accents.
    _ = try add("Mahnung" + String(repeating: "x", count: 50_000), to: store)
    _ = try add("Bescheide" + String(repeating: "\u{301}", count: 50_000) + " Ende", to: store)
    for word in ["mahnung", "bescheid"] {
        let excerpt = try #require(try await store.search(word, limit: 1).first).excerpt
        #expect(text(excerpt).unicodeScalars.count <= 152, "\(word)")
    }
}

/// How a document writes something and how the user types it.
@Test(arguments: [
    ("DE89 3704 0044 0532 0130 00", "DE89370400440532013000", "DE89 3704 0044 0532 0130 00"),
    ("DE89370400440532013000", "de89 3704 0044 0532 0130 00", "DE89370400440532013000"),
    ("DE89 3704 0044 0532 0130 00", "de89 3704 0044 05", "DE89 3704 0044 0532 0130 00"),
    ("DE89 3704 0044 0532 0130 00", "3704 0044", "3704|0044"),
    ("Hausratversiche-\nrung", "hausratversicherung", "Hausratversiche- rung"), ("E-\nMail", "e-mail", "E- Mail"),
    ("Kfz-\nsteuer", "kfz", "Kfz- steuer"), ("Versiche\u{AD}\nrung", "versicherung", "Versicherung"),
    ("Hausrat", "Haus\u{AD}rat", "Hausrat"), ("\u{FB01}nanzamt Au\u{FB02}age", "finanzamt auflage", "finanzamt|Auflage"),
    ("Finanzamt", "\u{FB01}nanzamt", "Finanzamt"), ("1.234,56 Euro", "1234,56", "1.234,56"), ("1234,56 Euro", "1.234,56", "1234,56"),
    ("1.234,56 Euro", "1.234,56", "1.234,56"), ("Firma Müller", "mueller", "Müller"), ("Große Äcker", "aecker", "Äcker"),
])
func findsOtherWaysToWriteIt(written: String, query: String, found: String) async throws {
    let library = try TestLibrary(), store = library.store
    _ = try add("Etwas ganz anderes", to: store)
    let id = try add("Anfang. \(written), Ende", to: store)
    let hits = try await store.search(query, limit: 9)
    #expect(hits.map(\.documentID) == [id])
    #expect(marked(try #require(hits.first).excerpt) == found.split(separator: "|").map(String.init))
}

/// 500 pages in which every word is a match, and a query that repeats itself.
@Test(.timeLimit(.minutes(1))) func longDocumentsAndQueriesStayFast() async throws {
    let library = try TestLibrary(), store = library.store
    let page = Array(repeating: "Beitrag 2026", count: 150).joined(separator: " ")
    _ = try add(Array(repeating: page, count: 500).joined(separator: "\n"), to: store)
    let query = Array(repeating: "beitrag 2026", count: 2_000).joined(separator: " ")
    #expect(try await store.search(query, limit: 9).count == 1)
    #expect(try await store.search(query.replacing(" ", with: "-"), limit: 9).count == 1)
    #expect(try await store.search((0..<5_000).map { "wort\($0)" }.joined(separator: " "), limit: 9).isEmpty)
}

@Test func only20DifferentWordsOfAQueryCount() async throws {
    let library = try TestLibrary(), store = library.store
    let words = (1...20).map { "wort\($0)" }
    _ = try add(words.joined(separator: " "), to: store)
    #expect(try await store.search((words + ["fehlt"]).joined(separator: " "), limit: 9).count == 1)
    let repeated = Array(repeating: "wort1", count: 30) + ["fehlt"]
    #expect(try await store.search(repeated.joined(separator: " "), limit: 9).isEmpty)
}

/// Whoever types on does not wait for the search before.
@Test func aCancelledSearchStops() async throws {
    let library = try TestLibrary(), store = library.store
    _ = try add("Beitrag", to: store)
    let search = Task {
        while !Task.isCancelled { await Task.yield() }
        return try await store.search("beitrag", limit: 9)
    }
    search.cancel()
    await #expect(throws: CancellationError.self) { try await search.value }
    // The next one works.
    #expect(try await store.search("beitrag", limit: 9).count == 1)
}

/// Searches wait for each other and leave all other connections alone.
@Test(.timeLimit(.minutes(1))) func searchesDoNotHoldUpMoves() async throws {
    let library = try TestLibrary(), store = library.store
    let id = try await library.addDocument()
    #expect(store.searches.configuration.readonly && store.searches.configuration.maximumReaderCount == 1)
    let started = AsyncStream<Void>.makeStream(), end = DispatchSemaphore(value: 0)
    let long = Task { try await store.searches.read { _ in started.continuation.yield(); end.wait() } }
    for await _ in started.stream { break }
    let waiting = (1...8).map { _ in Task { try await store.search("beitrag", limit: 9) } }
    _ = try await library.services().filer
        .move(id, to: library.a.id, subfolder: nil, name: "x.pdf", kind: .filing, trigger: .user)
    end.signal()
    try await long.value
    for search in waiting { #expect(try await search.value.isEmpty) }
    #expect(try store.document(id)?.state == .filed)
}

@Test func keepsTextAndIndexTogether() async throws {
    let library = try TestLibrary(), store = library.store
    let id = try add("Erste Seite", "Zweite Seite", title: "Alt", to: store)
    let pages = [PageText(page: 2, text: "Hinten ß", source: .ocr), PageText(page: 1, text: "Vorne Mu\u{308}", source: .embedded)]
    #expect(try store.text(of: id).map(\.text) == ["Erste Seite", "Zweite Seite"])
    try store.saveText(pages, for: id)
    #expect(try store.text(of: id) == [pages[1], pages[0]])
    #expect(try await store.search("seite", limit: 9).isEmpty)
    #expect(try await store.search("vorne hinten", limit: 9).count == 1)

    var document = try #require(try store.document(id))
    document.metadata?.title = "Neu"
    document.metadata?.tags = ["Etikett"]
    try store.save(document)
    #expect(try await store.search("alt", limit: 9).isEmpty)
    #expect(try await store.search("neu etikett vorne", limit: 9).count == 1)
    document.metadata = nil
    try store.save(document)
    #expect(try await store.search("neu", limit: 9).isEmpty)
    #expect(try await store.search("vorne", limit: 9).count == 1)

    try store.saveText([], for: id)
    #expect(try store.text(of: id).isEmpty)
    #expect(try await store.search("vorne", limit: 9).isEmpty)
    #expect(try await store.database.read { try String.fetchAll($0, sql: "PRAGMA integrity_check") } == ["ok"])
    #expect(try await store.database.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM document_search") } == 1)
}

/// Whoever logs the error must not log the document.
@Test func errorsContainNoText() async throws {
    let library = try TestLibrary(), store = library.store
    let secret = PageText(page: 1, text: "geheim", source: .ocr)
    let error = try #require(#expect(throws: (any Error).self) { try store.saveText([secret], for: DocumentID()) })
    let messages = [String(describing: error), String(reflecting: error), error.localizedDescription]
    #expect(messages.filter { $0.contains("geheim") } == [])

    let id = try add("Text", to: store)
    try store.save(StoredSuggestion(
        documentID: id, suggestion: nil, modelID: "m", promptVersion: "1", seconds: 1, createdAt: Date()))
    try await store.database.write { try $0.execute(sql: #"UPDATE suggestion SET answer = '{"metadata": "geheim"'"#) }
    #expect(throws: StoreError.damaged) { try store.latestSuggestion(for: id) }
}

/// Everything stays, and what was saved before the search existed is found. The app uses `open(at:)`, which looks
/// for damage first and must not take an old database for a damaged one.
@Test(arguments: [false, true]) func opensADatabaseOfVersion2(asTheApp: Bool) async throws {
    let url = URL.temporaryDirectory.appending(path: "SearchIndexTests-\(UUID().uuidString).sqlite")
    defer { for end in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path() + end) } }
    let old = try DatabasePool(path: url.path()), id = DocumentID(), plain = DocumentID(), folder = FolderID()
    try Schema.migrator.migrate(old, upTo: "v2")
    try await old.write { db in
        try db.execute(sql: """
            INSERT INTO folder VALUES (1, '\(folder.rawValue)', 'A', NULL, '', 0, 1);
            INSERT INTO document VALUES (7, '\(id.rawValue)', 'filed', 'folder', '\(folder.rawValue)', 'x.pdf', 'Scan.pdf', 5, 6, 'ab',
                '[]', 'Rechnung', 'Müller & Söhne', '2026-03-14', 2026, 'Große Straße', '["Garten","Weg"]', '\(folder.rawValue)', 1, 2);
            INSERT INTO document VALUES (9, '\(plain.rawValue)', 'review', 'inbox', NULL, 'y.pdf', 'y.pdf', 6, 6, NULL,
                '[]', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 1, NULL);
            INSERT INTO document_text VALUES ('\(id.rawValue)', 2, 'hinten Versiche-' || char(10) || 'rung', 'ocr'), ('\(id.rawValue)', 1, 'vorne ' || char(64257) || 'nanzamt', 'ocr');
            INSERT INTO suggestion VALUES (1, '\(id.rawValue)', NULL, 'm', '1', 2, 3);
            INSERT INTO decision VALUES (1, '\(id.rawValue)', '\(folder.rawValue)',
                '{"documentType":"Rechnung","title":"Große Straße","tags":[]}', 1, 1, 0, 3, 1);
            INSERT INTO journal SELECT 1, '\(UUID())', 'filing', 'user', id, NULL, 'inbox', NULL, 'x.pdf', 'folder', chosen_folder_id,
                'x.pdf', 5, 6, 'ab', NULL, 'done', 0, 0 FROM document WHERE number = 7;
            INSERT INTO finished_move SELECT id, 'before' FROM journal;
            """)
    }
    try old.close()
    let store = try asTheApp ? SQLiteStore.open(at: url) : SQLiteStore(url: url, bootSession: "now")
    defer { try? store.close() }
    #expect(try store.replacement() == nil)
    for query in ["muller", "mueller", "strasse", "rechnung", "garten", "weg vorne hinten", "finanzamt", "versicherung"] {
        #expect(try await store.search(query, limit: 9).map(\.documentID) == [id], "\(query)")
    }
    #expect(try store.text(of: id).map(\.text) == ["vorne \u{FB01}nanzamt", "hinten Versiche-\nrung"])
    #expect(try store.document(id)?.metadata?.sender == "Müller & Söhne" && store.document(plain)?.metadata == nil)
    #expect(try store.latestSuggestion(for: id)?.modelID == "m")
    #expect(try store.confirmedFilings().map(\.title) == ["Große Straße"])
    #expect(try store.decisions().map(\.isActive) == [true])
    #expect(try store.entriesToCheck().count == 1)
    #expect(try await store.database.read { try String.fetchAll($0, sql: "PRAGMA integrity_check") } == ["ok"])
}
