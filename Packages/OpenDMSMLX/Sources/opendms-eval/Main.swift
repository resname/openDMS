import Foundation
import OpenDMSPlatform
import OpenDMSSamples

/// Measures how well the models file documents. Reads files, never moves or changes them.
@main
struct Main {
    static let usage = """
        usage: opendms-eval samples --model 2b|4b|9b [--repeat <runs>]
               opendms-eval invented --part <part> --models <list> [--quality <list>] [--folders <language>]
                                    [--details <file>]
               opendms-eval run <folder> --models <list> [--details <file>]

        samples    classifies the 20 short invented documents that are built into this tool,
                   as text and without checks
        invented   reads, classifies and checks harder invented documents, drawn as scans
        run        the same with your own documents. Each subfolder of <folder> is named like
                   the folder that is right for its documents, or _Review if none fits.
                   folders.json in <folder> can list other folders than the starter set.

        --model    the Qwen3.5 model; loaded from Hugging Face if it is missing, after asking
        --models   one or more of 2b, 4b, 9b and apple, with commas
        --repeat   how many runs to do in one process, 1 if left out
        --part     tuning, or report for the final numbers. tuning-series and report-series have
                   several letters of each sender, to measure the rule for automatic filing
        --quality  one or more of clean, photo, worn and poor, with commas; all if left out
        --folders  the starter set to file into: german or english; german if left out
        --details  a new file that gets one line for every document. With your own documents
                   it contains personal data. Without it, only counts are shown.
        --models-folder
                   where models are stored, by default
                   ~/Library/Application Support/openDMS/Models
        """

    static func main() async {
        do {
            var arguments = CommandLine.arguments.dropFirst()
            switch arguments.popFirst() {
            case "samples":
                try await SamplesCommand(options: Options(arguments, allowed: ["--model", "--repeat"])).run()
            case "invented":
                let allowed: Set = ["--part", "--models", "--quality", "--folders", "--details"]
                try await InventedCommand(options: Options(arguments, allowed: allowed)).run()
            case "run":
                try await RunCommand(options: Options(arguments, allowed: ["--models", "--details"], takesFolder: true)).run()
            case "--help", "-h", "help": print(usage)
            default: throw UsageError(message: "Which command?")
            }
        } catch let error as UsageError {
            fail("\(error.message)\n\n\(usage)", status: 64)
        } catch {
            fail(describe(error), status: 1)
        }
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case DownloadError.checksumMismatch(let file):
            "\(file) is not the expected file and was thrown away. Run the command again."
        case DownloadError.notEnoughDiskSpace(let needed):
            "Not enough free disk space. The download needs \(needed.formatted(.byteCount(style: .file)))."
        case DownloadError.http(let status):
            "Hugging Face answered with HTTP status \(status). Try again later."
        case is URLError:
            "\(error.localizedDescription) Run the command again; the download continues where it stopped."
        case let error as ModelNotAvailable:
            "The model \(error.model) cannot be used on this Mac: \(error.problem)"
        case EvaluationSet.LoadingError.missing(let part):
            "The part \(part.rawValue) of the invented documents is not in this build."
        default:
            withoutHomeFolder("\(error)")
        }
    }

    private static func fail(_ message: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data("\(withoutHomeFolder(message))\n".utf8))
        exit(status)
    }
}

struct UsageError: Error {
    let message: String
}

/// Pairs of `--name value`, after a folder for the command that takes one.
struct Options {
    private var values: [String: String] = [:]
    private var path: String?

    init(_ arguments: ArraySlice<String>, allowed: Set<String>, takesFolder: Bool = false) throws {
        var rest = arguments
        if takesFolder, let first = rest.first, !first.hasPrefix("--") { path = rest.removeFirst() }
        while let name = rest.popFirst() {
            guard allowed.contains(name) || name == "--models-folder" else {
                // An argument that is no option can be the path of a document.
                throw UsageError(message: name.hasPrefix("--") ? "Unknown option: \(name)" : "There is an argument too many.")
            }
            guard let value = rest.popFirst(), !value.hasPrefix("--") else {
                throw UsageError(message: "\(name) needs a value.")
            }
            values[name] = value
        }
    }

    func model() throws -> LocalModel {
        guard let model = values["--model"].flatMap({ ModelChoice(rawValue: $0.lowercased()) })?.localModel else {
            throw UsageError(message: "--model must be 2b, 4b or 9b.")
        }
        return model
    }

    func modelChoices() throws -> [ModelChoice] {
        guard let models: [ModelChoice] = list("--models") else {
            throw UsageError(message: "--models must be one or more of 2b, 4b, 9b and apple, with commas.")
        }
        return models
    }

    func qualities() throws -> [ScanQuality] {
        if values["--quality"] == nil { return ScanQuality.allCases }
        guard let qualities: [ScanQuality] = list("--quality") else {
            throw UsageError(message: "--quality must be one or more of clean, photo, worn and poor, with commas.")
        }
        return qualities
    }

    func folderLanguage() throws -> StarterFolders.Language {
        guard let value = values["--folders"] else { return .german }
        guard let language = StarterFolders.Language(rawValue: value.lowercased()) else {
            throw UsageError(message: "--folders must be german or english.")
        }
        return language
    }

    func part() throws -> EvaluationSet.Part {
        guard let part = values["--part"].flatMap(EvaluationSet.Part.init) else {
            throw UsageError(
                message: "--part must be one of \(EvaluationSet.Part.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return part
    }

    func runs() throws -> Int {
        guard let text = values["--repeat"] else { return 1 }
        guard let runs = Int(text), runs > 0 else { throw UsageError(message: "--repeat must be 1 or more.") }
        return runs
    }

    func folder() throws -> URL {
        guard let path else { throw UsageError(message: "Which folder?") }
        return Self.url(path, .isDirectory)
    }

    var details: URL? { values["--details"].map { Self.url($0, .notDirectory) } }

    var modelsFolder: URL {
        values["--models-folder"].map { Self.url($0, .isDirectory) }
            ?? .applicationSupportDirectory.appending(path: "openDMS/Models", directoryHint: .isDirectory)
    }

    /// Nil if the option is missing or one of its values is unknown.
    private func list<Value: RawRepresentable>(_ name: String) -> [Value]? where Value.RawValue == String {
        guard let names = values[name]?.lowercased().split(separator: ",") else { return nil }
        let known = names.compactMap { Value(rawValue: String($0)) }
        return known.count == names.count && !known.isEmpty ? known : nil
    }

    private static func url(_ path: String, _ hint: URL.DirectoryHint) -> URL {
        URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: hint)
    }
}
