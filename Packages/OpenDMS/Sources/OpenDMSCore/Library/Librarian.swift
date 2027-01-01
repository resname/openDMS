import Foundation

/// What `Librarian.compare` has found out. Each document is in at most one list. (`ComparisonResult` is a
/// type of Foundation.)
public struct ComparisonReport: Equatable, Sendable {
    /// Renamed or moved without the app. The index has the new place now.
    public internal(set) var moved: [DocumentID] = []
    /// Nowhere in the library, after two complete searches.
    public internal(set) var missing: [DocumentID] = []
    /// Were missing, and their file is in the library. `filed` again, or in review if something about
    /// the file is still open.
    public internal(set) var returned: [DocumentID] = []
    /// Filed or missing, but the file is in the inbox by now. Nothing changed: whoever scans the inbox
    /// has to find the document by the file ID.
    public internal(set) var inInbox: [DocumentID] = []
    /// Nobody can say where the file is, so nothing changed. Not everything could be searched, the user
    /// has to settle the folder first, or there is another file that could be the document. The next
    /// comparison looks again.
    public internal(set) var unchecked: [DocumentID] = []
}

/// Keeps the index in line with what the user does in Finder or on the iPhone.
public struct Librarian: Sendable {
    private let files: any FileStore
    private let store: any Store
    private let roots: Roots
    private let filer: Filer
    private let clock: @Sendable () -> Date

    public init(
        files: any FileStore, store: any Store, roots: Roots, filer: Filer, clock: @escaping @Sendable () -> Date
    ) {
        self.files = files
        self.store = store
        self.roots = roots
        self.filer = filer
        self.clock = clock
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
}
