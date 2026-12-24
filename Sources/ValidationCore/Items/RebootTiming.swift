import Foundation

/// One T08 run. The board supplies the sequence; only the host supplies elapsed time.
/// Slot 0 is boot 1 (before rebooting), slot N is STOP after the final return.
final class RebootTiming {
    struct Gap {
        let bounds: ClosedRange<TimeInterval>
        let start: TimeInterval?
        let end: TimeInterval?
        var observed: TimeInterval? {
            guard let start, let end else { return nil }
            return end - start
        }
    }

    private struct Mark {
        let window: ClosedRange<TimeInterval>
        let sampled: Bool
    }

    private let target: Int
    private var marks: [Mark] = []
    private var lastReadStart: TimeInterval
    private var regressed = false
    private var lastProgress: (log: String, received: TimeInterval)?
    private(set) var stalledInterval: TimeInterval?

    init(target: Int, start: TimeInterval) {
        self.target = target
        lastReadStart = start
    }

    var completed: Int { max(0, marks.count - 1) }

    /// Only a successful read of the previous state bounds the next marker from below.
    /// A duplicate narrows that window without moving a previously observed timestamp.
    func observe(_ log: String, during read: ClosedRange<TimeInterval>) {
        // The first read may have seen the marker at its very end. The latest
        // one proves it was still current only as of its start. Exclude both.
        stalledInterval = nil
        if let lastProgress, lastProgress.log == log {
            let minimum = read.lowerBound - lastProgress.received
            if minimum >= Double(Thresholds.maxOfflineSeconds),
               !(marks.isEmpty && log.hasSuffix(" INSTALLED")) {
                stalledInterval = minimum
            }
        } else {
            lastProgress = (log, read.upperBound)
        }

        let line = log.lastIndex(of: "\n").map { log[log.index(after: $0)...] } ?? log[...]
        let words = line.split(separator: " ")
        guard words.count >= 2 else { return }
        let index: Int
        switch words[1] {
        case "INSTALLED": index = -1
        case "boot":
            guard words.count == 3, let n = Int(words[2]), n > 0, n <= target else { return }
            index = n - 1
        case "STOP":
            guard words.count == 3, words[2] == "target=\(target)" else { return }
            index = target
        default: return
        }

        // Never allocate based on a corrupt count larger than the entire log.
        guard index <= log.utf8.count, index >= marks.count - 1 else {
            regressed = true
            return
        }
        let window = lastReadStart...read.upperBound
        while marks.count <= index {
            marks.append(Mark(window: window, sampled: marks.count == index))
        }
        lastReadStart = read.lowerBound
    }

    /// A stale log only proves a slow reboot if its counter can be trusted.
    func hasCurrentBoot(in log: String) -> Bool {
        !regressed && !marks.isEmpty && marks.count <= target
            && validBoots(log.split(separator: "\n")[...], count: marks.count)
    }

    /// Validate the full sequence only when deciding a result. Missed host samples
    /// are allowed, but the board must have recorded every boot in order.
    private func validBoots(_ lines: ArraySlice<Substring>, count: Int) -> Bool {
        guard lines.count == count + 1, lines.first?.hasSuffix(" INSTALLED") == true else { return false }
        for (offset, line) in lines.dropFirst().enumerated() {
            let fields = line.split(separator: " ")
            guard fields.count == 3, fields[1] == "boot", Int(fields[2]) == offset + 1
            else { return false }
        }
        return true
    }

    func gaps(for log: String) -> [Gap]? {
        guard !regressed, target > 0, completed == target else { return nil }
        let lines = log.split(separator: "\n")
        guard lines.last?.hasSuffix(" STOP target=\(target)") == true,
              validBoots(lines.dropLast(), count: target) else { return nil }
        return zip(marks, marks.dropFirst()).map { a, b in
            let lower = max(0, b.window.lowerBound - a.window.upperBound)
            let upper = b.window.upperBound - a.window.lowerBound
            return Gap(bounds: lower...upper,
                       start: a.sampled ? a.window.upperBound : nil,
                       end: b.sampled ? b.window.upperBound : nil)
        }
    }

    struct Summary {
        let average: Measurement
        let longest: Measurement
        let bounds: ClosedRange<TimeInterval>
        var averageText: String { average.value.display.replacingOccurrences(of: " s", with: "s") }
        var longestText: String { longest.value.display.replacingOccurrences(of: " s", with: "s") }

        init(_ gaps: ArraySlice<Gap>) {
            // A known span gives a mean even if one intermediate read was missed.
            if let start = gaps.first?.start, let end = gaps.last?.end {
                average = .num("平均起回间隔", ((end - start) / Double(gaps.count)).rounded(.down), "s")
            } else {
                average = .text("平均起回间隔", "—")
            }
            let low = gaps.map(\.bounds.lowerBound).max() ?? 0
            let high = gaps.map(\.bounds.upperBound).max() ?? 0
            bounds = low...high
            let limit = Double(Thresholds.maxOfflineSeconds)
            let measured = gaps.compactMap(\.observed)
            let missed = measured.count != gaps.count
            if !missed, (high < limit || low >= limit), let maxGap = measured.max() {
                longest = .num("最长起回间隔", maxGap.rounded(.down), "s")
            } else {
                let span = high < limit && high.rounded(.up) == limit
                    ? "<\(Int(limit))s" : "\(Int(low))–\(Int(high.rounded(.up)))s"
                longest = .text("最长起回间隔", span + (missed ? "（含漏采）" : "（采样范围）"))
            }
        }
    }

    func anomalies(_ gaps: [Gap]) -> String {
        var notes: [String] = []
        let missed = marks.indices.filter { !marks[$0].sampled }
        if !missed.isEmpty {
            let numbers = missed.prefix(20).map { String($0 + 1) }.joined(separator: "、")
            notes.append("主机漏采 \(missed.count) 个启动标记（boot \(numbers)\(missed.count > 20 ? "…" : "")），间隔按主机采样范围判定。")
        }
        for (i, gap) in gaps.enumerated() where gap.bounds.upperBound >= Double(Thresholds.maxOfflineSeconds) {
            notes.append("第 \(i + 1) 次重启的间隔范围 \(Int(gap.bounds.lowerBound))–\(Int(gap.bounds.upperBound.rounded(.up)))s。")
            if notes.count >= 20 { break }
        }
        return notes.isEmpty ? "无异常。" : notes.joined(separator: "\n\n")
    }
}
