import Foundation
import OpenDMSCore

/// An invented German document and how it should be filed.
public struct SampleDocument: Equatable, Sendable {
    public let id: String
    /// Empty if no folder fits.
    public let acceptedFolders: [String]
    public let belongsInReview: Bool
    /// Empty if the document names no sender.
    public let senderContains: String
    public let date: CalendarDate?
    public let text: String
}

public enum SampleDocuments {
    public static var all: [SampleDocument] { file.documents }
    public static var folders: [FolderChoice] { file.folders }

    private static let file = load()

    private static func load() -> (documents: [SampleDocument], folders: [FolderChoice]) {
        // The file is part of the build, so failing to read it is a programming error.
        guard let url = Bundle.module.url(forResource: "samples", withExtension: "json")
        else { fatalError("samples.json is missing") }
        do { return try decode(Data(contentsOf: url)) } catch { fatalError("samples.json is malformed: \(error)") }
    }

    static func decode(_ data: Data) throws -> (documents: [SampleDocument], folders: [FolderChoice]) {
        struct File: Decodable {
            struct Folder: Decodable {
                let name, description: String
            }
            struct Document: Decodable {
                let id: String
                let acceptedFolders: [String]
                let belongsInReview: Bool
                let senderContains, date, text: String
            }
            let folders: [Folder]
            let documents: [Document]
        }

        let file = try JSONDecoder().decode(File.self, from: data)
        let documents = try file.documents.map {
            let date = CalendarDate(iso: $0.date)
            if date == nil, !$0.date.isEmpty {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Wrong date in sample \($0.id)"))
            }
            return SampleDocument(
                id: $0.id, acceptedFolders: $0.acceptedFolders, belongsInReview: $0.belongsInReview,
                senderContains: $0.senderContains, date: date, text: $0.text)
        }
        return (documents, file.folders.map { FolderChoice(name: $0.name, details: $0.description) })
    }
}
