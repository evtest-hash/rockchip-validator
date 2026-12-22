import Foundation
import ValidationCore

/// How one item reads on screen.
///
/// The record keeps three axes apart — did it run, what did it conclude, does it have anything to
/// conclude — and it must, because collapsing them is exactly how the previous generation came to
/// report our own failed reads as defective material. Collapsing them *for display* is a different
/// act, and it belongs here, on this side of the boundary, where a view can be changed without
/// touching a verdict.
package enum Conclusion: Equatable {
    case passed
    case notPassed(String)
    /// Measured and recorded; this item has no criteria to pass or fail.
    case recordOnly
    /// Nothing was established. Ours to fix, not the board's.
    case noResult(String)
    /// It never began, and the reason is a precondition rather than a fault.
    case skipped(String)

    package var label: String {
        switch self {
        case .passed:     return "通过"
        case .notPassed:  return "不合格"
        case .recordOnly: return "仅记录"
        case .noResult:   return "未得结果"
        case .skipped:    return "跳过"
        }
    }

    package var detail: String? {
        switch self {
        case let .notPassed(w), let .noResult(w), let .skipped(w): return w
        case .passed, .recordOnly: return nil
        }
    }

    /// Whether this ends the run. Only a verdict against the material does.
    package var terminatesRun: Bool { if case .notPassed = self { return true }; return false }

    package static func of(_ r: ItemResult) -> Conclusion? {
        guard let execution = r.execution else { return nil }
        switch execution {
        case let .notStarted(why):  return .skipped(why)
        case let .interrupted(why): return .noResult(why)
        case let .invalid(why):     return .noResult(why)
        case .completed:
            switch r.verdict {
            case .passed?:            return .passed
            case let .notPassed(why)?: return .notPassed(why)
            case .noCriterion?:       return .recordOnly
            case nil:                 return .noResult("已执行完毕，但未能读出判据")
            }
        }
    }
}

package enum ItemDisplayState: Equatable {
    case pending, running, notRun
    case done(Conclusion)
}

/// How a board's run ended, or that it has not. A reading of the record, not state anyone keeps.
package enum Ending: Equatable {
    case running, completed
    case failed(String), noResult(String)

    package var title: String {
        switch self {
        case .running:   return "验证进行中"
        case .completed: return "验证完成"
        case .failed:    return "已得出结论"
        case .noResult:  return "未得结果"
        }
    }
}

extension Bench {
    /// Where the row lands: what the board is doing, or where it stopped.
    package var processTarget: Selection {
        if let code = runningCode { return .item(code) }
        if let code = terminatedAt { return .item(code) }
        if let last = items.last(where: { results[$0.code] != nil }) {
            return .item(last.code)
        }
        return .summary
    }

    package var stateText: String { isFinished ? finishedText : runningText }

    private var runningText: String {
        guard let code = runningCode, let item = item(code) else {
            return maskromSeen ? "准备中" : "等待设备"
        }
        let head = "\(code) \(item.title)"
        guard let away = stalledFlashDuration else { return head }
        return head + " · 最后活跃 \(formatDuration(away))"
    }

    /// The one-line fact under the chip: how the run ended, and how long it took.
    ///
    /// This is where "it stopped at T06" belongs — a fact about the run. The chip above stays at
    /// 已结束 for it, because what T06 found is the report's business, not this row's.
    private var finishedText: String {
        let took = totalDuration.map { " · 历时 \(formatDuration($0))" } ?? ""
        switch ending {
        case let .failed(at):   return "在 \(at) 得出结论后结束\(took)"
        case let .noResult(at): return "未得结果，中止于 \(at)\(took)"
        case .completed, .running:
            return took.isEmpty ? "执行完毕" : "跑完全部选定项\(took)"
        }
    }

    package var chipTitle: String {
        switch ending {
        case .running:            return isFlashStalled ? "刷写无进度" : "验证中"
        case .noResult:           return "未得结果"
        case .completed, .failed: return "已结束"
        }
    }
}

extension ItemDisplayState {
    /// Short label for accessibility announcements and text contexts.
    package var accessibilityLabel: String {
        switch self {
        case .pending: return "未开始"
        case .running: return "正在执行"
        case .notRun:  return "未执行"
        case let .done(outcome):
            return outcome.label
        }
    }
}

extension Bench {
    package var subtitle: String {
        var parts: [String] = ["\(self.model.displayName) · \(self.flow.displayName)"]
        if let s = self.startedAt {
            parts.append("\(operatorStamp.string(from: s)) 起")
        }
        if let d = self.totalDuration {
            parts.append("历时 \(formatDuration(d))")
        } else if let s = self.startedAt {
            parts.append("已运行 \(formatDuration(Date().timeIntervalSince(s)))")
        }
        return parts.joined(separator: " · ")
    }
}

package func historyTally(_ runs: [Run]) -> String {
    let bad = runs.filter { !$0.notPassedItems.isEmpty || $0.stoppedAt != nil }
    let short = runs.filter { $0.notPassedItems.isEmpty && $0.stoppedAt == nil
                                 && !$0.notRunItems.isEmpty }
    if !bad.isEmpty { return "❌ \(bad.count) 块不合格" }
    if !short.isEmpty { return "⚠️ \(short.count) 块未跑完" }
    return "✅ \(runs.count) 块通过"
}
