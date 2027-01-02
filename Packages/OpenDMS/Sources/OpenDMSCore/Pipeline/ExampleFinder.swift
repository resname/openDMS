import Foundation

/// Finds earlier decisions of the user that help the model with a new document.
public struct ExampleFinder: Sendable {
    /// Senders are named at the beginning, and a very long document must not take longer.
    private static let charactersToRead = 20_000

    private let store: any Store

    public init(store: any Store) { self.store = store }

    /// At most three and all different: first the newest of the same sender, then the most similar ones.
    ///
    /// - Parameters:
    ///   - sender: `nil` if it is not known yet. Then it is the first sender in the text of whom the
    ///     user has filed something.
    ///   - text: All of the recognized text.
    public func examples(sender: String?, text: String) throws -> [FilingExample] {
        let filings = try store.confirmedFilings()
        guard !filings.isEmpty else { return [] }
        let text = String(text.prefix(Self.charactersToRead))
        let folders = Dictionary(uniqueKeysWithValues: try store.folders().map { ($0.id, $0.path) })
        var examples: [FilingExample] = []
        func add(_ filings: some Sequence<ConfirmedFiling>) {
            for filing in filings where examples.count < PromptBuilder.maxExamples {
                guard let folder = folders[filing.folderID] else { continue }
                let example = FilingExample(
                    sender: filing.sender ?? "", documentType: filing.documentType, title: filing.title, folder: folder)
                if !examples.contains(example) { examples.append(example) }
            }
        }

        if let sender = sender ?? Self.knownSender(in: text, filings) { add(filings.of(sender)) }
        if examples.count < PromptBuilder.maxExamples {
            let byID = Dictionary(uniqueKeysWithValues: filings.map { ($0.documentID, $0) })
            // More than needed, because some can be the same.
            add(try store.similarFiled(to: text, limit: 10).compactMap { byID[$0] })
        }
        return examples
    }

    /// The first one in the text, because others follow in the small print, such as the bank.
    private static func knownSender(in text: String, _ filings: [ConfirmedFiling]) -> String? {
        let normalized = SenderMatcher.normalize(text)
        let words = Set(normalized.split(separator: " ")), searched = " \(normalized) "
        let found = Set(filings.compactMap(\.sender)).compactMap { sender -> (sender: String, place: Range<String.Index>)? in
            let name = SenderMatcher.normalize(sender)
            guard let first = name.split(separator: " ").first, words.contains(first),
                  let place = searched.range(of: " \(name) ", options: .literal)
            else { return nil }
            return (sender, place)
        }
        // `Stadtwerke Köln` before `Stadtwerke`. The last step only makes the order certain.
        return found.sorted {
            ($0.place.lowerBound, $1.place.upperBound, $0.sender) < ($1.place.lowerBound, $0.place.upperBound, $1.sender)
        }
        // Knows that `ing` can also be an engineer.
        .first { SenderMatcher.occurs($0.sender, in: text) }?.sender
    }
}

private struct Kind: Hashable { let sender: String?, type: String }

extension [ConfirmedFiling] {
    /// Where the user filed documents of this sender and type, one entry per document, newest first.
    /// For `AnalysisContext.sameSenderAndType`. It can decide that a document is filed without the
    /// user, so only `AutomaticFiling` says what is the same.
    public func folders(sender: String, type: String) -> EarlierFilings {
        func metadata(_ kind: Kind) -> DocumentMetadata {
            DocumentMetadata(documentType: kind.type, sender: kind.sender, date: nil, referenceYear: nil, title: "", tags: [])
        }
        let wanted = metadata(Kind(sender: sender, type: type))
        func folders(_ matches: (DocumentMetadata, DocumentMetadata) -> Bool) -> [FolderID] {
            filter(by: { Kind(sender: $0.sender, type: $0.documentType) }) { matches(metadata($0), wanted) }.map(\.folderID)
        }
        return EarlierFilings(
            confirming: folders(AutomaticFiling.isSameKind), possible: folders(AutomaticFiling.isPossiblySameKind))
    }

    /// Also with misreadings, because the model only sees them as examples.
    fileprivate func of(_ sender: String) -> [ConfirmedFiling] {
        filter(by: \.sender) { $0.map { SenderMatcher.same($0, sender) } ?? false }
    }

    /// Asks only once for each value, because there are few of them and comparing takes time.
    private func filter<Value: Hashable>(
        by value: (ConfirmedFiling) -> Value, where matches: (Value) -> Bool
    ) -> [ConfirmedFiling] {
        var known: [Value: Bool] = [:]
        return filter { filing in
            let value = value(filing)
            if let result = known[value] { return result }
            let result = matches(value)
            known[value] = result
            return result
        }
    }
}
