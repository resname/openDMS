import Darwin
import Foundation
import OpenDMSCore
import OpenDMSMLX
import OpenDMSPlatform
import OpenDMSSamples
import Synchronization

/// Classifies the invented documents, once per run, and prints counts.
///
/// Mismatches are printed with the answer. That is only allowed because the content is
/// invented; a command for real documents must print counts only.
struct SamplesCommand {
    let options: Options

    func run() async throws {
        let model = try options.model()
        let runs = try options.runs()
        guard let directory = try await modelFolder(for: model) else { return }

        let samples = SampleDocuments.all
        let instructions = PromptBuilder.instructions(folders: SampleDocuments.folders, examples: [])
        let classifier = MLXClassifier(model: model, directory: directory)

        print("\nModel   \(model.repository) @ \(model.revision.prefix(8))")
        print("System  \(Self.system)")
        print("""

            Counted: \(samples.count) invented documents per run. Every document counts in every column.
            Folder   an accepted folder; for the \(samples.count { $0.acceptedFolders.isEmpty }) documents that fit nowhere, NONE
            Date     the document's date; where the document has none, an empty answer
            Sender   contains the expected name; where the document has none, an empty answer

            """)
        var results: [RunResult] = []
        for number in 1...runs {
            results.append(await run(number, samples: samples, instructions: instructions, with: classifier))
        }
        print(Self.table(of: results, sampleCount: samples.count))
    }

    // MARK: Model

    /// Nil if the user does not want the download.
    private func modelFolder(for model: LocalModel) async throws -> URL? {
        let downloader = ModelDownloader(root: options.modelsFolder, session: URLSession(configuration: .ephemeral))
        let directory = await downloader.directory(for: model)
        // With ~ instead of the home folder, so that the output names nobody.
        let folder = (options.modelsFolder.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
        print("Models are stored in \(folder)")
        if await downloader.isComplete(model) { return directory }

        print("""
            \(model.descriptor.displayName) is not there yet, or not completely.
            Download it from huggingface.co? \(model.totalSize.formatted(.byteCount(style: .file))) in total. [y/N]
            """, terminator: " ")
        guard let answer = readLine()?.lowercased(), ["y", "yes"].contains(answer) else {
            print("Nothing was downloaded.")
            return nil
        }
        let progress = ProgressLine()
        defer { print() }
        return try await downloader.download(model) { progress.show($0) }
    }

    // MARK: One run

    private struct RunResult {
        var folders = 0, dates = 0, senders = 0, invalid = 0, failed = 0
        var seconds: [Double] = []
        var before = 0, loaded = 0, unloaded = 0
    }

    private func run(
        _ number: Int, samples: [SampleDocument], instructions: String, with classifier: MLXClassifier
    ) async -> RunResult {
        print("Run \(number)")
        var result = RunResult()
        result.before = Self.memoryFootprint()
        for sample in samples {
            let request = ClassificationRequest(
                instructions: instructions, documentText: sample.text,
                folderNames: SampleDocuments.folders.map(\.name))
            let start = ContinuousClock.now
            let outcome: Result<ClassificationAnswer, any Error>
            do { outcome = .success(try await classifier.classify(request)) } catch { outcome = .failure(error) }
            result.seconds.append((ContinuousClock.now - start) / .seconds(1))
            count(outcome, for: sample, in: &result)
        }
        result.loaded = Self.memoryFootprint()
        await classifier.unload()
        result.unloaded = Self.memoryFootprint()
        return result
    }

    private func count(
        _ outcome: Result<ClassificationAnswer, any Error>, for sample: SampleDocument, in result: inout RunResult
    ) {
        do {
            let answer = try outcome.get()
            let suggestion = try AnswerParser.parse(answer, folderNames: SampleDocuments.folders.map(\.name))
            let score = SampleScore(answer: answer, folderName: suggestion.folderName, sample: sample)
            result.folders += score.folder ? 1 : 0
            result.dates += score.date ? 1 : 0
            result.senders += score.sender ? 1 : 0
            let wrong = [(score.folder, "folder"), (score.date, "date"), (score.sender, "sender")]
                .filter { !$0.0 }.map(\.1)
            if !wrong.isEmpty {
                print("  \(sample.id): wrong \(wrong.joined(separator: ", ")) -> \(answer)")
            }
        } catch ClassifierError.invalidAnswer {
            result.invalid += 1
            print("  \(sample.id): invalid answer")
        } catch {
            result.failed += 1
            print("  \(sample.id): failed: \(error)")
        }
    }

    // MARK: Output

    private static func table(of results: [RunResult], sampleCount: Int) -> String {
        func column(_ text: String, _ width: Int = 10) -> String {
            String(repeating: " ", count: max(0, width - text.count)) + text
        }
        let titles = ["Run", "Folder", "Date", "Sender", "Invalid", "Failed", "Median s", "First s"]
            + ["MB before", "MB loaded", "MB after"]
        let rows = results.enumerated().map { index, result in
            let sorted = result.seconds.sorted()
            let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
            return ["\(index + 1)", "\(result.folders)/\(sampleCount)", "\(result.dates)/\(sampleCount)",
                    "\(result.senders)/\(sampleCount)", "\(result.invalid)", "\(result.failed)",
                    String(format: "%.1f", median), String(format: "%.1f", result.seconds.first ?? 0),
                    "\(result.before)", "\(result.loaded)", "\(result.unloaded)"]
        }
        let lines = ([titles] + rows).map { row in
            row.enumerated().map { column($1, $0 == 0 ? 3 : 10) }.joined()
        }
        return "\n" + lines.joined(separator: "\n") + """


            Median s  seconds per document. First s includes loading the model.
            MB        memory of this process: before loading, with the model, after unloading it
            """
    }

    private static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let memory = ProcessInfo.processInfo.physicalMemory / (1 << 30)
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var chip = [UInt8](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &chip, &size, nil, 0)
        return "\(String(decoding: chip.prefix { $0 != 0 }, as: UTF8.self)), \(memory) GB, "
            + "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// `phys_footprint`, the number that Activity Monitor shows as memory, in MB.
    private static func memoryFootprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS, "task_info failed")
        return Int(info.phys_footprint / 1_000_000)
    }
}

/// Compares an answer with what is expected. The rules are those of the measurements
/// during planning, so that the counts can be compared.
private struct SampleScore {
    let folder, date, sender: Bool

    init(answer: ClassificationAnswer, folderName: String?, sample: SampleDocument) {
        folder = folderName.map(sample.acceptedFolders.contains) ?? sample.acceptedFolders.isEmpty
        date = Self.isoDate(answer.date) == (sample.date?.iso ?? "")
        sender = sample.senderContains.isEmpty
            ? answer.sender.isEmpty
            : answer.sender.lowercased().contains(sample.senderContains.lowercased())
    }

    /// Also accepts `D.M.YYYY` and `D-M-YYYY`.
    private static func isoDate(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /([0-9]{1,2})[.\-]([0-9]{1,2})[.\-]([0-9]{4})/),
              let day = Int(match.1), let month = Int(match.2)
        else { return text }
        return "\(match.3)-\(String(format: "%02d", month))-\(String(format: "%02d", day))"
    }
}

/// One line in the terminal that counts up.
private final class ProgressLine: Sendable {
    private let shown = Mutex(-1)

    func show(_ share: Double) {
        let percent = Int(share * 100)
        shown.withLock { shown in
            guard percent != shown else { return }
            shown = percent
            print("\rDownloaded \(percent) %", terminator: "")
            fflush(stdout)
        }
    }
}
