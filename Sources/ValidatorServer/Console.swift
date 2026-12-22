import Foundation
import ValidationCore
import ValidationSession

/// Snapshots can be applied independently after a page reload or SSE reconnect.
struct Console: Encodable {
    let batches: [Card]
    let requests: [Submission]
    let tabStatus: String?

    /// Keep the same result in every tab, including tabs opened after completion.
    @MainActor static func tabStatus(_ batches: [Batch], requests: [Submission]) -> String? {
        let ids = Set(requests.compactMap(\.batchID))
        let boards = batches.filter { ids.contains($0.batchID) }.flatMap(\.benches)
        let running = boards.filter(\.isRunning)
        var parts: [String] = []
        if requests.contains(where: { $0.status == .failed }) { parts.append("验证未开始") }
        if requests.contains(where: { $0.status == .interrupted }) { parts.append("已中断") }
        var failed = false, noResult = false
        for board in boards {
            switch board.ending {
            case .failed: failed = true
            case .noResult: noResult = true
            case .completed, .running: break
            }
        }
        if failed { parts.append("不合格") }
        if noResult { parts.append("未得结果") }
        if running.contains(where: \.isFlashStalled) { parts.append("刷写无进度") }
        if let first = running.first {
            let stage = first.stateText
            parts.append(running.allSatisfy { $0.stateText == stage } ? stage : "\(running.count) 进行中")
            parts.append("\(boards.count - running.count)/\(boards.count) 完成")
        }
        let preparing = requests.filter { $0.status == .preparing }
        if !preparing.isEmpty {
            parts.append(preparing.contains { $0.asset != nil } ? "正在准备镜像" : "准备中")
        }
        if parts.isEmpty { return boards.isEmpty ? nil : "验证完成" }
        return parts.joined(separator: " · ")
    }

    struct Card: Encodable {
        let id: String
        let model: String
        let flow: String
        let startedText: String
        let benches: [Row]

        @MainActor init(_ batch: Batch) {
            id = batch.batchID
            model = batch.model.code
            flow = batch.flow.displayName
            startedText = batch.startedText
            benches = batch.benches.map(Row.init)
        }
    }

    struct Row: Encodable {
        let id: String
        let serial: String?
        let portChain: String
        let stateText: String
        let chipTitle: String
        let isFinished: Bool
        let tone: String
        let processTarget: String
        let runningCode: String?
        let progress: String?
        let longTest: LongTestProgress?
        let longFraction: Double?
        let longProgressText: String?
        let resultCount: Int
        let step: Step?

        struct Step: Encodable {
            let label, valueText: String
            let fraction: Double?
            let seconds: Bool
        }

        @MainActor init(_ bench: Bench) {
            id = bench.plan.runID
            serial = bench.serial
            portChain = bench.portChain
            stateText = bench.stateText
            chipTitle = bench.chipTitle
            isFinished = bench.isFinished
            switch bench.ending {
            case .running: tone = bench.isFlashStalled ? "stalled" : "normal"
            case .noResult: tone = "noResult"
            case .completed, .failed: tone = "finished"
            }
            switch bench.processTarget {
            case .item(let code): processTarget = code
            case .summary: processTarget = "summary"
            }
            runningCode = bench.runningCode
            longTest = bench.runningCode.flatMap(bench.longProgress)
            longFraction = longTest?.fraction
            longProgressText = longTest?.progressText
            resultCount = bench.results.count
            step = bench.runningCode.flatMap(bench.stepProgress).map {
                Step(label: $0.label, valueText: $0.valueText, fraction: $0.fraction, seconds: $0.metric == .seconds)
            }
            progress = step.map { "\($0.label) \($0.valueText)" }
                ?? longTest.map { "\($0.phase) \($0.progressText)" }
        }
    }
}

struct StartBatch: Decodable {
    let requestID: UUID
    let selection: BatchSelection
    let deviceIDs: Set<String>
}

/// A receipt is independent of the report. A replayed POST only reads this
/// receipt, including when the original process stopped during a run.
struct Submission: Codable {
    enum Status: String, Codable { case preparing, running, finished, failed, interrupted }
    let requestID: UUID
    let deviceIDs: Set<String>
    var status: Status
    var batchID: String?
    var error: String?
    var asset: String?
    var done: Int64?
    var total: Int64?
    var doneText: String?
    var totalText: String?
}

struct Device: Encodable {
    let deviceID: String
    let socket: String
    let pid: String
    let inUse: Bool
}

struct BoardDetails: Encodable {
    let board: Console.Row
    let items: [TestItem]
    let results: [String: ItemResult]
    let scale: RunScale
    let title, subtitle, endingTitle, ending: String
    let stoppedReason, reportError, reportName: String?
    let hasFolder: Bool
    let states: [String: State]
}

extension BoardDetails {
    struct State: Encodable {
        let kind: String
        let label: String
        let detail: String?
        let values: [String]
        let keyNames: [String]

        @MainActor init(_ code: String, on bench: Bench) {
            let state = bench.displayState(of: code)
            label = state.accessibilityLabel
            switch state {
            case .notRun: kind = "notRun"
            case .pending: kind = "pending"
            case .running: kind = "running"
            case .done(.passed): kind = "passed"
            case .done(.recordOnly): kind = "recordOnly"
            case .done(.notPassed): kind = "notPassed"
            case .done(.skipped): kind = "skipped"
            case .done(.noResult): kind = "noResult"
            }
            detail = bench.results[code]?.detail
            values = bench.results[code]?.measurements.map(\.value.display) ?? []
            keyNames = ReportRenderer.keyMeasurements(for: code)
        }
    }

    @MainActor init(_ bench: Bench) {
        board = Console.Row(bench)
        title = bench.title
        subtitle = bench.subtitle
        endingTitle = bench.ending.title
        switch bench.ending {
        case .completed: ending = "completed"; stoppedReason = nil
        case .running: ending = "running"; stoppedReason = nil
        case .failed(let reason): ending = "failed"; stoppedReason = reason
        case .noResult(let reason): ending = "noResult"; stoppedReason = reason
        }
        items = bench.items
        results = bench.results
        states = Dictionary(uniqueKeysWithValues: bench.items.map { ($0.code, State($0.code, on: bench)) })
        scale = bench.plan.scale
        reportError = bench.reportError
        reportName = bench.reportURL?.lastPathComponent
        hasFolder = bench.isFinished && bench.runFolder.map {
            FileManager.default.isReadableFile(atPath: $0.appendingPathComponent("run.json").path)
        } == true
    }
}
