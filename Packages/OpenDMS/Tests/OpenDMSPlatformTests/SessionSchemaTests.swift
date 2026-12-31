import Foundation
import FoundationModels
import OpenDMSCore
import Testing
@testable import OpenDMSPlatform

private func schemaJSON(folders: [String]) throws -> [String: Any] {
    let data = try JSONEncoder().encode(AnswerSchema.make(folderNames: folders))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Follows a `$ref` into `$defs`, because the framework moves named schemas there.
private func property(_ name: String, in schema: [String: Any]) throws -> [String: Any] {
    let properties = try #require(schema["properties"] as? [String: Any])
    let property = try #require(properties[name] as? [String: Any])
    guard let reference = property["$ref"] as? String else { return property }
    let definitions = try #require(schema["$defs"] as? [String: Any])
    return try #require(definitions[String(reference.split(separator: "/").last ?? "")] as? [String: Any])
}

@Test func listsTheFieldsInTheOrderOfThePrompt() throws {
    let schema = try schemaJSON(folders: ["Auto", "Wohnen"])
    let fields = ["documentType", "sender", "date", "referenceYear", "title", "tags", "folder", "suggestedFolder"]
    // JSON objects have no order. The framework states it in `x-order`, and the
    // MLX adapter writes the grammar in that order.
    #expect(schema["x-order"] as? [String] == fields)
    #expect(Set(try #require(schema["required"] as? [String])) == Set(fields))
    #expect(schema["additionalProperties"] as? Bool == false)
}

@Test func allowsOnlyTheConfiguredFoldersAndNone() throws {
    let folder = try property("folder", in: schemaJSON(folders: ["Auto", "Wohnen"]))
    #expect(folder["type"] as? String == "string")
    #expect(folder["enum"] as? [String] == ["NONE", "Auto", "Wohnen"])
}

/// A folder can get this name in Finder. Then no document can be filed into it, but all others can.
@Test func allowsAFolderWithTheNameNone() throws {
    let folder = try property("folder", in: schemaJSON(folders: ["Auto", "NONE"]))
    #expect(Set(try #require(folder["enum"] as? [String])) == ["NONE", "Auto"])
}

@Test func allowsAtMostThreeTags() throws {
    let tags = try property("tags", in: schemaJSON(folders: ["Auto", "Wohnen"]))
    #expect(tags["type"] as? String == "array")
    #expect(tags["maxItems"] as? Int == 3)
}
