import SwiftUI

struct ProbeWindow: View {
    let model: ProbeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Probe version \(model.version)")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(model.version == "1" ? Color.blue : Color.green, in: .rect(cornerRadius: 8))
                Spacer()
                if let run = model.snapshot.run { Text("Run \(run)").font(.title2) }
            }
            accessLine.font(.title3)
            if let problem = model.snapshot.folderProblem {
                warning("The folder cannot be read right now (\(problem)).")
            }
            if let problem = model.snapshot.saveProblem { warning(problem) }

            HStack {
                Button("Choose Folder…", action: model.chooseFolder)
                Button("Save Log", action: model.saveLog).disabled(model.snapshot.run == nil)
                Button("Copy Summary", action: model.copySummary).disabled(model.snapshot.run == nil)
                Spacer()
                Button("Start New Run…", action: model.startNewRun).disabled(!isWatching)
            }
            if let message = model.message { Text(message).foregroundStyle(.secondary) }

            Table(rows.reversed()) {
                TableColumn("Time") { Text(LocalTime.text($0.line.time)).monospacedDigit() }.width(150)
                TableColumn("File") { Text($0.line.file.map { "#\($0)" } ?? "–") }.width(40)
                TableColumn("Type") { Text($0.line.kind?.rawValue ?? "–") }.width(45)
                TableColumn("Bytes") { Text($0.line.size.map(String.init) ?? "–").monospacedDigit() }.width(80)
                TableColumn("Event") { Text($0.line.event) }
                TableColumn("Trigger") { Text($0.line.trigger?.rawValue ?? "–") }.width(60)
            }

            if model.snapshot.alreadyThere > 0 {
                Text("Files that were in the folder before the run and are not counted: \(model.snapshot.alreadyThere)")
            }
            if model.snapshot.rehashesDue > 0 {
                Text("Not finished yet: \(model.snapshot.rehashesDue) repeat checks are still due. Leave the app open.")
                    .foregroundStyle(.orange)
            }
            Text(model.snapshot.summary).font(.callout.monospaced()).textSelection(.enabled)
        }
        .padding()
        .frame(minWidth: 760, minHeight: 560)
    }

    private struct Row: Identifiable {
        let id: Int
        let line: LogLine
    }

    private var rows: [Row] {
        model.snapshot.lines.enumerated().map { Row(id: $0.offset, line: $0.element) }
    }

    private var isWatching: Bool {
        if case .granted = model.snapshot.access { true } else { false }
    }

    @ViewBuilder private var accessLine: some View {
        switch model.snapshot.access {
        case .noFolder: Text("No folder chosen yet")
        case .granted(let text): Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .notReadableYet:
            Label("The saved permission works, but the folder cannot be read yet. Probe keeps trying.",
                  systemImage: "hourglass").foregroundStyle(.orange)
        case .lost(let reason): Label("Access lost: \(reason)", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}
