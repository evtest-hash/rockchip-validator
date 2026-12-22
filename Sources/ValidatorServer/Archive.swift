import Foundation
import ValidationCore
import ValidationSession

/// Only complete records, their original reports and their own logs are published.
/// No HTTP parameter is accepted as a path to a batch or board.
struct Archive {
    let root: URL

    struct Record {
        let run: Run
        let folder: URL
        let report: URL?

        var archiveName: String {
            let stem = report.map { String($0.lastPathComponent.dropLast("-报告.md".count)) }
                ?? "\(run.batchID)-\(run.boardName)"
            let safe = SafePath.component(stem, maxLength: 200) ?? SafePath.component(run.runID)
            return (safe ?? "rockchip-validator") + ".tar.gz"
        }
    }

    struct History: Encodable {
        struct Line: Encodable { let id, board, outcome: String; let reportName: String? }
        let batchID, startedText, model, flow, tally: String
        let runs: [Line]
    }

    private func children(_ folder: URL, directories: Bool) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard SafePath.isContained(folder, in: root),
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        else { return [] }
        return files.filter { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink == false else { return false }
            return directories ? values.isDirectory == true : values.isRegularFile == true
        }
    }

    private func folders() -> [URL] {
        let dated = children(root, directories: true).filter { $0.lastPathComponent != "images" }.map {
            ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        return dated.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func records(in batch: URL) -> [Record] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return children(batch, directories: true).compactMap { folder in
            let files = children(folder, directories: false)
            guard let record = files.first(where: { $0.lastPathComponent == "run.json" }),
                  let data = try? Data(contentsOf: record),
                  let run = try? decoder.decode(Run.self, from: data),
                  run.schemaVersion == Run.currentSchema else { return nil }
            let name = "\(run.batchID)-\(run.boardName)-报告.md"
            let report = files.first { $0.lastPathComponent == name }
            return Record(run: run, folder: folder, report: report)
        }
    }

    func record(id: String) async -> Record? {
        await Task.detached { () -> Record? in
            for batch in folders() {
                if let found = records(in: batch).first(where: { $0.run.runID == id }) { return found }
            }
            return nil
        }.value
    }

    func completed(_ submission: Submission) -> Bool {
        guard let batch = submission.batchID, SafePath.component(batch) == batch else { return false }
        let boardIDs = records(in: root.appendingPathComponent(batch)).map(\.run.board.socket)
        return submission.deviceIDs.isSubset(of: boardIDs)
    }

    func history() async -> [History] {
        await Task.detached {
            folders().prefix(50).compactMap { folder -> History? in
                let rows = records(in: folder).sorted { $0.run.boardName < $1.run.boardName }
                guard let first = rows.first?.run else { return nil }
                let start = rows.compactMap(\.run.startedAt).min().map { operatorStamp.string(from: $0) }
                return History(batchID: folder.lastPathComponent, startedText: start ?? folder.lastPathComponent,
                               model: first.model.code, flow: first.flow.displayName,
                               tally: historyTally(rows.map(\.run)), runs: rows.map {
                    History.Line(id: $0.run.runID, board: $0.run.boardName,
                                 outcome: ReportRenderer.outcome($0.run), reportName: $0.report?.lastPathComponent)
                })
            }
        }.value
    }

    private func logFiles(_ past: Record) -> [String: [URL]] {
        var files: [String: [URL]] = [:]
        let logs = past.folder.appendingPathComponent("logs")
        guard SafePath.isContained(logs, in: past.folder) else { return [:] }
        for directory in children(logs, directories: true) {
            let code = directory.lastPathComponent
            guard past.run.items.contains(where: { $0.code == code }) else { continue }
            files[code] = children(directory, directories: false)
        }
        return files
    }

    func logs(_ past: Record) -> [String: [String]] {
        logFiles(past).mapValues { $0.map(\.lastPathComponent).sorted() }
    }

    func log(_ past: Record, item: String, name: String) -> URL? {
        logFiles(past)[item]?.first { $0.lastPathComponent == name }
    }

    // tar receives only the enumerated files. Never include images or service state.
    func export(_ record: Record? = nil) async throws -> URL {
        try await Task.detached {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let output = temp.appendingPathExtension("tar.gz")
            defer { try? FileManager.default.removeItem(at: temp) }
            let selected = record.map { [$0] } ?? folders().flatMap(records)
            let paths = selected.flatMap { past -> [URL] in
                [past.folder.appendingPathComponent("run.json")] + [past.report].compactMap { $0 }
                    + logFiles(past).values.flatMap { $0 }
            }
            let relative = paths.map { String($0.path.dropFirst(root.path.count + 1)) }
            try (relative.joined(separator: "\0") + (relative.isEmpty ? "" : "\0"))
                .write(to: temp, atomically: true, encoding: .utf8)
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-czf", output.path, "-C", root.path, "--null", "--no-recursion", "-T", temp.path]
            try tar.run()
            tar.waitUntilExit()
            guard tar.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: output)
                throw CocoaError(.fileWriteUnknown)
            }
            return output
        }.value
    }
}
