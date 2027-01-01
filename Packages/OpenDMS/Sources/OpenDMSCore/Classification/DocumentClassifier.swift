/// The text of one page and where it came from.
public struct PageText: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case embedded, ocr }

    public let page: Int
    public let text: String
    /// `ocr` if at least a part of the text was read from an image and can contain mistakes.
    public let source: Source
    /// False if the page shows clearly more writing than was read. Then a person must look at
    /// the document, even if the text seems to be enough.
    public let isComplete: Bool

    public init(page: Int, text: String, source: Source, isComplete: Bool = true) {
        self.page = page
        self.text = text
        self.source = source
        self.isComplete = isComplete
    }
}

/// A configured folder as the model sees it.
public struct FolderChoice: Equatable, Sendable {
    public let name: String
    public let details: String

    public init(name: String, details: String) {
        self.name = name
        self.details = details
    }
}

/// An earlier decision by the user, shown to the model.
public struct FilingExample: Equatable, Sendable {
    public let sender, documentType, title, folder: String

    public init(sender: String, documentType: String, title: String, folder: String) {
        self.sender = sender
        self.documentType = documentType
        self.title = title
        self.folder = folder
    }
}

public struct ClassificationRequest: Sendable {
    public let instructions: String
    public let documentText: String
    public let folderNames: [String]

    public init(instructions: String, documentText: String, folderNames: [String]) {
        self.instructions = instructions
        self.documentText = documentText
        self.folderNames = folderNames
    }
}

/// The answer exactly as the model wrote it. `AnswerParser` makes it usable.
public struct ClassificationAnswer: Codable, Equatable, Sendable {
    public var documentType, sender, date, referenceYear, title: String
    public var tags: [String]
    public var folder, suggestedFolder: String

    public init(
        documentType: String, sender: String, date: String, referenceYear: String, title: String,
        tags: [String], folder: String, suggestedFolder: String
    ) {
        self.documentType = documentType
        self.sender = sender
        self.date = date
        self.referenceYear = referenceYear
        self.title = title
        self.tags = tags
        self.folder = folder
        self.suggestedFolder = suggestedFolder
    }
}

public struct DocumentMetadata: Codable, Equatable, Sendable {
    public var documentType: String
    public var sender: String?
    public var date: CalendarDate?
    public var referenceYear: Int?
    public var title: String
    public var tags: [String]

    public init(
        documentType: String, sender: String?, date: CalendarDate?, referenceYear: Int?,
        title: String, tags: [String]
    ) {
        self.documentType = documentType
        self.sender = sender
        self.date = date
        self.referenceYear = referenceYear
        self.title = title
        self.tags = tags
    }
}

public struct Suggestion: Codable, Equatable, Sendable {
    public var metadata: DocumentMetadata
    public var folderName: String?
    public var suggestedFolder: String?

    public init(metadata: DocumentMetadata, folderName: String?, suggestedFolder: String?) {
        self.metadata = metadata
        self.folderName = folderName
        self.suggestedFolder = suggestedFolder
    }
}

public struct ModelDescriptor: Codable, Equatable, Sendable {
    public let id, displayName: String
    public let contextTokens: Int

    public init(id: String, displayName: String, contextTokens: Int) {
        self.id = id
        self.displayName = displayName
        self.contextTokens = contextTokens
    }
}

public enum ClassifierAvailability: Equatable, Sendable {
    case available
    case unavailable(ClassifierProblem)
}

public enum ClassifierProblem: Codable, Equatable, Sendable {
    case notDownloaded, notEnoughMemory, unreachable, deviceNotEligible, appleIntelligenceOff, notReady
    /// The model runs on a server elsewhere, so it must not get any text.
    case remoteModel
    /// The server cannot show where the model runs, so it must not get any text.
    case modelLocationUnknown
    /// The user has not chosen a model yet.
    case notChosen
}

public enum ClassifierError: Error, Equatable {
    case refused
    case invalidAnswer
    case contextTooLong
    case unavailable(ClassifierProblem)
}

/// A local model that fills the fields of `ClassificationAnswer`.
public protocol DocumentClassifier: Sendable {
    var descriptor: ModelDescriptor { get }
    /// Throws only if the task is cancelled.
    func availability() async throws -> ClassifierAvailability
    func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer
    /// Throws if the memory could not be freed now.
    func unload() async throws
}
