import Foundation

/// What `Librarian.compare` has found out. Except for `changed`, each document is in at most one list.
/// (`ComparisonResult` is a type of Foundation.)
public struct ComparisonReport: Equatable, Sendable {
    /// Renamed or moved without the app. The index has the new place now.
    public internal(set) var moved: [DocumentID] = []
    /// The file has other content, and the index has forgotten the text. `readTexts` reads the new one.
    /// Place, date, sender and everything else are as before. Can also be in `moved` or `returned`.
    public internal(set) var changed: [DocumentID] = []
    /// Nowhere in the library, after two complete searches. A subfolder of the inbox is not a place for
    /// documents either.
    public internal(set) var missing: [DocumentID] = []
    /// Were missing, and their file is in the library. `filed` again, or in review if something about
    /// the file is still open.
    public internal(set) var returned: [DocumentID] = []
    /// Filed or missing, but the file is in the inbox by now. Nothing changed: whoever scans the inbox
    /// has to find the document by the file ID.
    public internal(set) var inInbox: [DocumentID] = []
    /// Nobody can say where the file is, or whether it still has the same content, so nothing changed.
    /// Not everything could be searched, the user has to settle the folder first, there is another file
    /// that could be the document, or the file was changed and its content is only in iCloud. The next
    /// comparison looks again.
    public internal(set) var unchecked: [DocumentID] = []
}

/// Keeps the index in line with what the user does in Finder or on the iPhone.
public struct Librarian: Sendable {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let recognizer: any TextRecognizer
    private let clock: @Sendable () -> Date
    private let openedText: Locked<FileEntry?>

    public init(
        files: any FileStore, store: any Store, roots: Roots, filer: Filer, recognizer: any TextRecognizer,
        clock: @escaping @Sendable () -> Date
    ) {
        self.init(
            files: files, store: store, roots: roots, filer: filer, recognizer: recognizer, clock: clock, openedText: Locked(nil))
    }

    /// For a repair in the app. Gives up on a file that takes too long, as the engine does.
    ///
    /// - Parameter parts: Those of the engine, which must not run meanwhile.
    public init(_ parts: EngineParts) {
        let folders = FolderService(files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer)
        self.init(
            files: parts.files, store: parts.store, roots: parts.roots, filer: parts.filer,
            recognizer: DocumentProcessor(parts, folders: folders).recognizer(DocumentProcessor.Hooks()), clock: parts.now)
    }

    /// - Parameter openedText: Gets the file whose text is being read, so that whoever ends the app can say that
    ///   this was no crash.
    init(
        files: any FileStore, store: any Store, roots: Roots, filer: Filer, recognizer: any TextRecognizer,
        clock: @escaping @Sendable () -> Date, openedText: Locked<FileEntry?>
    ) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.recognizer = recognizer
        self.clock = clock
        self.openedText = openedText
    }

    /// Compares the index with the library. Run it after `Recovery` and `FolderService.refresh`, at
    /// launch and hourly.
    ///
    /// Changes only the index, and never loads the content of a file. If a folder is only in iCloud, it
    /// asks for the names in it. Moves go on meanwhile, and a document that changes is left to the next
    /// run. What was found out before a cancellation stays.
    ///
    /// Documents in the inbox are not compared, and neither are those with a move that `Recovery` still
    /// has to settle or check.
    ///
    /// - Throws: `FilingError.store` if library or inbox is not there or cannot be read,
    ///   `CancellationError`, or an error of the store.
    public func compare() async throws -> ComparisonReport {
        do {
            var comparison = LibraryComparison(files: files, store: store, roots: roots, filer: filer, clock: clock)
            return try await comparison.run()
        } catch let error as FileStoreError {
            throw FilingError.store(error)
        }
    }

    /// Adds every supported file in the folders of the list that has no document yet. This is a repair
    /// after `SQLiteStore.setAsideAndCreate`, and can be repeated: then it adds what is still missing.
    /// Runs `compare` first.
    ///
    /// The engine must not run meanwhile: this has no turn among its steps, so both could read a text at the same
    /// time, and both would compare the library. Stop the engine and wait for the end of `stop` before.
    ///
    /// Run it after `FolderService.refresh`. If some folders could not be saved either, the user adds
    /// them first.
    ///
    /// Date, sender and title come from names in the form of this app. Any other name is the title. Text
    /// is read from files that are on the Mac, only for the search. No model is asked, and no file is
    /// moved, renamed or loaded. Nothing in the inbox is added.
    ///
    /// - Parameter progress: From 0 to 1.
    /// - Returns: Also what the new index cannot know.
    /// - Throws: `FilingError.store` if library or inbox is not there, `CancellationError`, or an error of
    ///   the store. What was added before stays.
    public func rebuildIndex(progress: @Sendable (Double) -> Void) async throws -> RebuildReport {
        progress(0)
        let comparison = try await compare()
        do {
            var rebuild = IndexRebuild(files: files, store: store, roots: roots, filer: filer, texts: texts, comparison: comparison)
            return try await rebuild.run(progress: progress)
        } catch let error as FileStoreError {
            throw FilingError.store(error)
        }
    }

    /// Reads documents in the library that have no text, only for the search: after an edit, after the
    /// user has filed them before they were read, or after `rebuildIndex` if they were only in iCloud.
    /// No model is asked, and no file is loaded.
    ///
    /// For the time after `compare`, in portions, so that the engine can go on with the inbox in between:
    /// `repeat { last = try await librarian.readTexts(after: last).last } while last != nil`
    ///
    /// - Throws: As `rebuildIndex`.
    public func readTexts(after last: DocumentID? = nil, atMost count: Int = 5) async throws -> TextPortion {
        do { return try await texts.readPortion(after: last, atMost: count) } catch let error as FileStoreError {
            throw FilingError.store(error)
        }
    }

    private var texts: TextReading {
        TextReading(files: files, store: store, roots: roots, filer: filer, recognizer: recognizer, opened: openedText)
    }
}
