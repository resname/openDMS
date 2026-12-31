import Foundation
import OpenDMSPlatform

/// Measures how well the models file documents. Reads files, never moves or changes them.
@main
struct Main {
    static let usage = """
        usage: opendms-eval samples --model 2b|4b|9b [--repeat <runs>] [--models <folder>]

        samples    classifies the 20 invented documents that are built into this tool

        --model    the Qwen3.5 model; loaded from Hugging Face if it is missing, after asking
        --repeat   how many runs to do in one process, 1 if left out
        --models   where models are stored, by default
                   ~/Library/Application Support/openDMS/Models
        """

    static func main() async {
        do {
            var arguments = CommandLine.arguments.dropFirst()
            switch arguments.popFirst() {
            case "samples": try await SamplesCommand(options: Options(arguments)).run()
            case "--help", "-h", "help": print(usage)
            default: throw UsageError(message: "Which command?")
            }
        } catch let error as UsageError {
            fail("\(error.message)\n\n\(usage)", status: 64)
        } catch {
            fail(describe(error), status: 1)
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case DownloadError.checksumMismatch(let file):
            "\(file) is not the expected file and was thrown away. Run the command again."
        case DownloadError.notEnoughDiskSpace(let needed):
            "Not enough free disk space. The download needs \(needed.formatted(.byteCount(style: .file)))."
        case DownloadError.http(let status):
            "Hugging Face answered with HTTP status \(status). Try again later."
        case is URLError:
            "\(error.localizedDescription) Run the command again; the download continues where it stopped."
        default:
            "\(error)"
        }
    }

    private static func fail(_ message: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(status)
    }
}

struct UsageError: Error {
    let message: String
}

/// Pairs of `--name value`.
struct Options {
    private var values: [String: String] = [:]

    init(_ arguments: ArraySlice<String>) throws {
        let known: Set = ["--model", "--repeat", "--models"]
        var rest = arguments
        while let name = rest.popFirst() {
            guard known.contains(name) else { throw UsageError(message: "Unknown option: \(name)") }
            guard let value = rest.popFirst(), !value.hasPrefix("--") else {
                throw UsageError(message: "\(name) needs a value.")
            }
            values[name] = value
        }
    }

    func model() throws -> LocalModel {
        switch values["--model"]?.lowercased() {
        case "2b": ModelCatalog.qwen2B
        case "4b": ModelCatalog.qwen4B
        case "9b": ModelCatalog.qwen9B
        default: throw UsageError(message: "--model must be 2b, 4b or 9b.")
        }
    }

    func runs() throws -> Int {
        guard let text = values["--repeat"] else { return 1 }
        guard let runs = Int(text), runs > 0 else { throw UsageError(message: "--repeat must be 1 or more.") }
        return runs
    }

    var modelsFolder: URL {
        if let path = values["--models"] {
            URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        } else {
            .applicationSupportDirectory.appending(path: "openDMS/Models", directoryHint: .isDirectory)
        }
    }
}
