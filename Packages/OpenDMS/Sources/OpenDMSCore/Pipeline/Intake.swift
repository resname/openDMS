import Foundation

/// Brings the documents of the inbox in line with what a scan has found.
///
/// A file is known by its ID first, then by its place. Nothing on the disk is changed.
struct Intake: Sendable {
    struct Findings: Equatable, Sendable {
        /// The files of pending documents that can be processed now.
        var ready: [DocumentID: FileEntry] = [:]
        var secondNames: [SecondName] = []
        /// Nobody can say now whose files these are. The next scan tries again.
        var unclear: [FileEntry] = []
        /// Here, documents should be, but not all folders could be searched for them.
        var lost: [URL] = []
        /// When to look again for what could not be read now, in seconds.
        var nextCheck: TimeInterval?
    }

    /// Another name of a file that is a document already, here or in the library.
    struct SecondName: Equatable, Sendable {
        let name: String
        let document: DocumentID
    }

    private let store: any Store
    private let files: any FileStore
    private let roots: Roots
    private let filer: Filer
    private let now: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    /// Files with the checksum that they had in exactly this version.
    private var checksums: [URL: (file: FileEntry, sha256: String)] = [:]
    /// Files that another app keeps, and the uptime of the next attempt.
    private var held: [URL: (file: FileEntry, failures: Int, next: TimeInterval)] = [:]

    init(_ parts: EngineParts) {
        store = parts.store
        files = parts.files
        roots = parts.roots
        filer = parts.filer
        now = parts.now
        uptime = parts.uptime
    }

    /// - Throws: `FilingError`, or an error of the store. Nothing is lost then, and the next scan does
    ///   the rest.
    mutating func take(_ scan: ScanResult) async throws -> Findings {
        let nextCheck = try await readChecksums(of: scan.ready)
        var findings = try await filer.exclusively { [self] in
            var pass = try pass(checksums.mapValues(\.sha256))
            return try pass.run(scan)
        }
        findings.nextCheck = nextCheck
        return findings
    }

    /// Shows files as documents that wait for iCloud.
    func showWaiting(_ entries: [FileEntry]) async throws {
        try await filer.exclusively {
            let pass = try pass([:])
            for entry in entries { try pass.showWaiting(entry) }
        }
    }

    private func pass(_ checksums: [URL: String]) throws -> IntakePass {
        IntakePass(
            store: store, finder: FileFinder(files: files, store: store, roots: roots), roots: roots, now: now(),
            checksums: checksums, folders: try store.folders(), planned: Set(try store.plannedEntries().compactMap(\.documentID)),
            inInbox: try store.documents(in: Set(DocumentState.allCases).subtracting([.filed, .missing])).filter(\.location.isInInbox))
    }

    /// Finds out whether files that nobody will read again were edited. Not inside `Filer.exclusively`,
    /// because it takes time: 30 seconds for each file that another app keeps. So there is only one such wait
    /// in each scan, and everything else has its turn before the same file is tried again.
    ///
    /// - Returns: In how many seconds it has to go on. `nil` if it is done.
    private mutating func readChecksums(of ready: [FileEntry]) async throws -> TimeInterval? {
        func isSame(_ url: URL, _ file: FileEntry) -> Bool { ready.contains { $0.url == url && $0 == file } }
        checksums = checksums.filter { isSame($0, $1.file) }
        held = held.filter { isSame($0, $1.file) }
        let documents = try store.documents(in: [.review, .leftInInbox])
        let unknown = try ready.filter { entry in
            guard checksums[entry.url] == nil else { return false }
            let owner = try store.document(fileID: entry.fileID)
            let atPlace = owner == nil ? documents.first { $0.location == .inbox(name: entry.composedName) } : nil
            guard let document = owner ?? atPlace else { return false }
            return document.state != .pending && document.sha256 != nil && document.size == entry.size
        }
        func next(_ entry: FileEntry) -> TimeInterval { held[entry.url]?.next ?? -.infinity }
        var due = unknown.filter { next($0) <= uptime() }.sorted { next($0) < next($1) }[...]
        while let entry = due.popFirst() {
            do {
                let sha256 = try await files.sha256(of: entry.url)
                if try files.entry(at: entry.url) == entry { checksums[entry.url] = (entry, sha256) }
                held[entry.url] = nil
            } catch FileStoreError.notLocal {
                try Task.checkCancellation()
                let failures = (held[entry.url]?.failures ?? 0) + 1
                held[entry.url] = (entry, failures, uptime() + RetrySchedule.delay(afterFailures: failures) / .seconds(1))
                break
            } catch is FileStoreError {
                continue
            }
        }
        return due.isEmpty ? held.values.map { $0.next - uptime() }.min() : 0
    }
}

extension FileEntry {
    var composedName: String { url.lastPathComponent.precomposedStringWithCanonicalMapping }
}

/// One run of `Intake`. Only inside `Filer.exclusively`.
struct IntakePass {
    private enum Condition { case ready, damaged, unsupported, notYet }
    private typealias Item = (entry: FileEntry, condition: Condition)

    let store: any Store
    let finder: FileFinder
    let roots: Roots
    let now: Date
    /// Only of files that could have been edited.
    let checksums: [URL: String]
    let folders: [Folder]
    /// Their moves are open, and only `Recovery` changes them.
    let planned: Set<DocumentID>
    /// Without missing ones.
    var inInbox: [Document]
    private var findings = Intake.Findings()

    init(
        store: any Store, finder: FileFinder, roots: Roots, now: Date, checksums: [URL: String], folders: [Folder],
        planned: Set<DocumentID>, inInbox: [Document]
    ) {
        self.store = store
        self.finder = finder
        self.roots = roots
        self.now = now
        self.checksums = checksums
        self.folders = folders
        self.planned = planned
        self.inInbox = inInbox
    }

    mutating func run(_ scan: ScanResult) throws -> Intake.Findings {
        let items: [Item] = scan.ready.map { ($0, .ready) } + scan.damaged.map { ($0, .damaged) }
            + scan.unsupported.map { ($0, .unsupported) } + (scan.waitingForICloud + scan.unsettled).map { ($0, .notYet) }
        let groups = Dictionary(grouping: items, by: \.entry.fileID).values
            .map { $0.sorted { $0.entry.composedName < $1.entry.composedName } }
            .sorted { $0[0].entry.composedName < $1[0].entry.composedName }
        // Known files first. They can have given their names to others.
        var strangers: [[Item]] = []
        for group in groups {
            try trying(group) { pass in
                if let owner = try pass.store.document(fileID: group[0].entry.fileID) {
                    try pass.update(owner, with: group)
                } else {
                    strangers.append(group)
                }
            }
        }
        for group in strangers { try trying(group) { try $0.takeStranger(group) } }
        try dropMissing(present: Set(items.map(\.entry.composedName) + scan.unreadable.map(finder.composedName)))
        return findings
    }

    /// One file must not stop the others.
    private mutating func trying(_ group: [Item], _ work: (inout IntakePass) throws -> Void) throws {
        do {
            try work(&self)
        } catch is FileStoreError {
            findings.unclear.append(group[0].entry)
        } catch StoreError.refused {
            findings.unclear.append(group[0].entry)
        }
    }

    // MARK: Known files

    private mutating func update(_ owner: Document, with group: [Item]) throws {
        if planned.contains(owner.id) { return }
        if let name = group.firstIndex(where: { owner.location == .inbox(name: $0.entry.composedName) }) {
            addSecondNames(group.enumerated().filter { $0.offset != name }.map(\.element), of: owner.id)
            return try apply(group[name], to: owner, from: owner)
        }
        if owner.state != .missing, try isAtItsPlace(owner) { return addSecondNames(group, of: owner.id) }
        // Nobody knows yet what becomes of it.
        if owner.state == .missing, group[0].condition == .notYet { return }

        addSecondNames(Array(group.dropFirst()), of: owner.id)
        var document = owner
        let name = group[0].entry.composedName
        if owner.location.isInInbox {
            document.location = .inbox(name: name)
        } else {
            // The user has put it back by hand.
            document.place(at: .inbox(name: name))
            document.state = .review
            document.reasons = owner.reasons.filter { $0.isForTheUserAlone && $0 != .returnedByUndo } + [.returnedByUndo]
        }
        // The name for the library ends like this one.
        if RelativePath(owner.originalName)?.fileExtension != RelativePath(name)?.fileExtension { document.originalName = name }
        try apply(group[0], to: document, from: owner)
    }

    /// Not if it only finds the file because upper and lower case do not count.
    private func isAtItsPlace(_ document: Document) throws -> Bool {
        guard let url = roots.url(for: document.location, folders: folders), let item = try finder.entry(at: url),
              item.fileID == document.fileID
        else { return false }
        return try finder.names(of: item, beside: url).contains(finder.composedName(url))
    }

    private mutating func addSecondNames(_ items: [Item], of id: DocumentID) {
        findings.secondNames += items.map { Intake.SecondName(name: $0.entry.composedName, document: id) }
    }

    /// Saves what follows from the condition of the file.
    ///
    /// - Parameter old: As it is in the store. `nil` for a new document.
    private mutating func apply(_ item: Item, to document: Document, from old: Document?) throws {
        var document = document
        let entry = item.entry, kept = document.reasons.filter(\.isForTheUserAlone)
        switch (item.condition, document.state) {
        case (.ready, .waitingForICloud), (.ready, .unsupported), (.ready, .missing):
            document.readAgain(entry)
        case (.ready, .review) where document.isDamagedFile || isEdited(document, entry),
             (.ready, .leftInInbox) where isEdited(document, entry):
            document.readAgain(entry)
        case (.damaged, .pending), (.damaged, .waitingForICloud), (.damaged, .unsupported), (.damaged, .missing),
             (.damaged, .review) where !document.isDamagedFile:
            document.readAgain(entry)
            document.state = .review
            document.reasons = kept + [.damaged]
            document.sha256 = nil
        case (.unsupported, .pending), (.unsupported, .waitingForICloud), (.unsupported, .missing):
            document.state = .unsupported
        default: break
        }
        if document != old {
            // It can have changed since the scan. Then the next one sees it.
            guard try finder.entry(at: entry.url) == entry else { return }
            try store.save(document)
            inInbox.removeAll { $0.id == document.id }
            if document.location.isInInbox { inInbox.append(document) }
        }
        if item.condition == .ready, document.state == .pending { findings.ready[document.id] = entry }
    }

    private func isEdited(_ document: Document, _ entry: FileEntry) -> Bool {
        guard let sha256 = document.sha256 else { return document.size != entry.size }
        return document.size != entry.size || checksums[entry.url].map { $0 != sha256 } ?? false
    }

    // MARK: Files with an unknown ID

    private mutating func takeStranger(_ group: [Item]) throws {
        let item = group.first { item in inInbox.contains { $0.location == .inbox(name: item.entry.composedName) } } ?? group[0]
        if item.condition == .notYet { return }
        let others = group.filter { $0.entry.url != item.entry.url }, name = item.entry.composedName
        if let known = inInbox.first(where: { $0.location == .inbox(name: name) }) {
            if planned.contains(known.id) { return }
            if known.reasons.contains(.fileReplaced) {
                addSecondNames(others, of: known.id)
                return try apply(item, to: known, from: known)
            }
            // If not everything can be searched, it is the same document as well: it gets read again.
            if let own = try? finder.file(withID: known.fileID), own.url != item.entry.url {
                try follow(known, to: own)
            } else {
                addSecondNames(others, of: known.id)
                return try takeNewFile(item, of: known)
            }
        }
        let document = Document(
            id: DocumentID(), state: .missing, location: .inbox(name: name), originalName: name, fileID: item.entry.fileID,
            size: item.entry.size, sha256: nil, reasons: [], metadata: nil, folderID: nil, receivedAt: now, filedAt: nil)
        addSecondNames(others, of: document.id)
        try apply(item, to: document, from: nil)
    }

    /// An app has saved the document into a new file, iCloud has given it a new ID, or it is the next
    /// scan with the same name.
    private mutating func takeNewFile(_ item: Item, of known: Document) throws {
        var document = known
        document.fileID = item.entry.fileID
        let isSame = known.sha256 != nil && known.size == item.entry.size && checksums[item.entry.url] == known.sha256
        if item.condition == .ready, !isSame {
            // Not known yet, because another app keeps the file.
            let isOpen = known.sha256 != nil && known.size == item.entry.size && checksums[item.entry.url] == nil
            if isOpen, known.state != .pending {
                findings.unclear.append(item.entry)
                return
            }
            document.readAgain(item.entry)
            try store.setAttempts(0, for: known.id)
        }
        try apply(item, to: document, from: known)
    }

    // MARK: Gone from the inbox

    /// Documents that wait for the user are not touched. Confirming one that is gone moves nothing.
    private mutating func dropMissing(present: Set<String>) throws {
        for document in inInbox where [.pending, .waitingForICloud, .unsupported].contains(document.state) {
            guard case .inbox(let name) = document.location, !present.contains(name), !planned.contains(document.id),
                  let url = roots.url(for: document.location, folders: folders)
            else { continue }
            do {
                guard try finder.entry(at: url) == nil else { continue }
                // Throws if it is not certain that it is gone.
                try follow(document, to: try finder.file(withID: document.fileID))
            } catch is FileStoreError {
                findings.lost.append(url)
            }
        }
    }

    /// - Parameter file: Where the file of the document is now. `nil` if it is gone.
    private mutating func follow(_ document: Document, to file: FileEntry?) throws {
        var moved = document
        let location = file.flatMap { isHidden($0) ? nil : roots.location(of: $0.url, folders: folders) }
        if let location {
            moved.place(at: location)
            if !location.isInInbox {
                // The user has filed it by hand.
                moved.state = .filed
                moved.reasons = []
                moved.filedAt = now
            }
        } else {
            moved.state = .missing
        }
        try store.save(moved)
        inInbox.removeAll { $0.id == moved.id }
        if moved.location.isInInbox, moved.state != .missing { inInbox.append(moved) }
    }

    /// For example in the trash.
    private func isHidden(_ file: FileEntry) -> Bool {
        guard let library = RelativePath(absolute: roots.library), let path = RelativePath(absolute: file.url)?.rest(after: library)
        else { return file.isHidden }
        return file.isHidden || path.names.contains { $0.hasPrefix(".") }
    }

    // MARK: iCloud

    func showWaiting(_ entry: FileEntry) throws {
        let name = entry.composedName
        let known = try store.document(fileID: entry.fileID) ?? inInbox.first { $0.location == .inbox(name: name) }
        var document = known ?? Document(
            id: DocumentID(), state: .pending, location: .inbox(name: name), originalName: name, fileID: entry.fileID,
            size: entry.size, sha256: nil, reasons: [], metadata: nil, folderID: nil, receivedAt: now, filedAt: nil)
        guard document.state == .pending, !planned.contains(document.id) else { return }
        document.state = .waitingForICloud
        try store.save(document)
    }
}

extension Document {
    /// The scanner could not open the file, so nobody has read it.
    fileprivate var isDamagedFile: Bool { sha256 == nil && reasons.contains(.damaged) }

    /// Its content is new. What only the user can settle stays.
    fileprivate mutating func readAgain(_ entry: FileEntry) {
        reasons = reasons.filter(\.isForTheUserAlone)
        // The user wanted this document in the inbox, so nobody else may file it.
        if state == .leftInInbox, !reasons.contains(.returnedByUndo) { reasons.append(.returnedByUndo) }
        state = .pending
        // Otherwise it would look as if the user had confirmed the file.
        if !reasons.contains(.fileReplaced) {
            fileID = entry.fileID
            size = entry.size
        }
    }
}

extension RelativePath {
    fileprivate var fileExtension: String? {
        names.last.map { ($0 as NSString).pathExtension.lowercased() }
    }
}
