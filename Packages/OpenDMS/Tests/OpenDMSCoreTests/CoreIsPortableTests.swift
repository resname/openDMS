import Foundation
import Testing

@Test func coreImportsFoundationOnly() throws {
    // Reads every .swift file below Sources/OpenDMSCore, located through #filePath.
    let imports = try importedModules(inSourcesOf: "OpenDMSCore")
    #expect(imports.subtracting(["Foundation"]).isEmpty)
}

@Test(arguments: [
    "import AppKit",
    "@preconcurrency import AppKit",
    "@testable import AppKit",
    "@_exported public import AppKit",
    "@_spi(Internal) import AppKit",
    "@preconcurrency\nimport AppKit",
    "public import AppKit",
    "package import AppKit",
    "internal import AppKit",
    "fileprivate import AppKit",
    "private import AppKit",
    "import struct AppKit.NSColor",
    "import class AppKit.NSWindow",
    "import enum AppKit.NSBezelStyle",
    "import protocol AppKit.NSMenuDelegate",
    "import typealias AppKit.NSColorName",
    "import func AppKit.NSBeep",
    "import let AppKit.NSAppKitVersionNumber",
    "import var AppKit.NSApp",
    "import AppKit.NSColor",
    "import `AppKit`",
    "import\n    AppKit",
    "import /* comment */ AppKit",
    "/* comment */ import AppKit // comment",
    "import Foundation; import AppKit",
    "#if os(macOS)\nimport AppKit\n#endif",
    "let url = \"https://example.com\"; import AppKit",
    "let open = \"/*\"\nimport AppKit",
    "let quote = #\"a \" /*\"#\nimport AppKit",
    "let text = \"\\(\"/*\")\"\nimport AppKit",
    "let pattern = /\"/\nimport AppKit",
])
func findsEveryFormOfImport(source: String) throws {
    #expect(try importedModules(in: source).contains("AppKit"))
}

@Test(arguments: [
    "// import AppKit",
    "/// import AppKit",
    "/* import AppKit */",
    "/* outer /* inner */ import AppKit */",
    "let a = \"import AppKit\"",
    "let a = \"\"\"\n    import AppKit\n    \"\"\"",
    "let a = #\"\"\"\n    \"\"\"\n    import AppKit\n    \"\"\"#",
    "#if canImport(AppKit)\n#endif",
    "let a = value.import\nlet b = AppKit",
    "let `import` = 1\nlet b = AppKit",
])
func ignoresImportsThatAreNotCode(source: String) throws {
    #expect(try importedModules(in: source).isEmpty)
}

private struct SourceError: Error {
    let reason: String
}

private func importedModules(inSourcesOf target: String) throws -> Set<String> {
    let directory = URL(filePath: #filePath)
        .deletingLastPathComponent()  // OpenDMSCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appending(path: "Sources/\(target)")
    let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }
        .filter { $0.pathExtension == "swift" } ?? []
    guard !files.isEmpty else { throw SourceError(reason: "No sources in \(directory.path())") }
    return try files.reduce(into: []) { modules, file in
        modules.formUnion(try importedModules(in: String(contentsOf: file, encoding: .utf8)))
    }
}

/// The names of the top-level modules that the source text imports.
///
/// `import` is a reserved word, so once comments and string literals are gone,
/// every bare `import` starts an import declaration, whatever precedes it.
private func importedModules(in source: String) throws -> Set<String> {
    let kinds: Set<String> = ["typealias", "struct", "class", "enum", "protocol", "let", "var", "func"]
    var words = try codeWithoutCommentsAndStrings(source)
        .matches(of: /`?[\p{L}\p{N}_]+`?|\S/)
        .map { String($0.output) }[...]
    var modules: Set<String> = []
    var previous = ""
    while let word = words.popFirst() {
        defer { previous = word }
        guard word == "import", previous != "." else { continue }
        if let next = words.first, kinds.contains(next) { words.removeFirst() }
        guard let module = words.first else { throw SourceError(reason: "import without a module") }
        modules.insert(module.trimmingCharacters(in: ["`"]))
    }
    return modules
}

private func codeWithoutCommentsAndStrings(_ source: String) throws -> String {
    var rest = source[...]
    var code = ""

    func skip(_ prefix: String) -> Bool {
        guard rest.hasPrefix(prefix) else { return false }
        rest.removeFirst(prefix.count)
        return true
    }

    while let character = rest.first {
        if skip("//") {
            rest = rest.drop { !$0.isNewline }
        } else if skip("/*") {
            var depth = 1
            while depth > 0 {
                if skip("/*") {
                    depth += 1
                } else if skip("*/") {
                    depth -= 1
                } else if rest.popFirst() == nil {
                    throw SourceError(reason: "Unterminated comment")
                }
            }
            code += " "
        } else if let match = rest.prefixMatch(of: /(#*)("""|")/) {
            let (opening, pounds, quotes) = match.output
            rest.removeFirst(opening.count)
            let closing = String(quotes) + String(pounds)
            let escape = "\\" + String(pounds)
            while !skip(closing) {
                // A single-line string ends with its line. This also limits the
                // damage if a quote in a regex literal is taken for a string.
                if quotes == "\"", rest.first?.isNewline == true { break }
                if skip(escape) {
                    // Interpolations may hold further strings.
                    if skip("(") {
                        var depth = 1
                        while depth > 0 {
                            switch rest.first {
                            case "(": depth += 1
                            case ")": depth -= 1
                            case "\"": rest = rest.dropFirst().drop { $0 != "\"" }
                            case nil: throw SourceError(reason: "Unterminated interpolation")
                            default: break
                            }
                            rest = rest.dropFirst()
                        }
                    } else {
                        rest = rest.dropFirst()
                    }
                } else if rest.popFirst() == nil {
                    throw SourceError(reason: "Unterminated string")
                }
            }
            code += " \"\" "
        } else {
            code.append(character)
            rest.removeFirst()
        }
    }
    return code
}
