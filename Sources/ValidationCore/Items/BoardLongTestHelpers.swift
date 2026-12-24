import Foundation

/// Deployment and outcome handling shared by the long-running tests T06, T07, T08 and E05.
enum LongTest {

    /// Wipes the board-side directory and starts the test. Always from scratch.
    ///
    /// There is no attach-or-take-over decision any more. A run is one invocation: if the app dies
    /// mid-run the run is lost, and the next start begins again. That is safe without stopping
    /// anything on the board because every board item is preceded by a flash in the same run —
    /// `Sequencer` refuses a sequence without one — so the previous instance died with the reboot.
    static func startFresh(_ bt: BoardTest, bound: Int, extraArgs: String = "",
                           into r: inout ItemResult) async -> BoardTest.ReadOutcome? {
        await bt.clean()
        guard let sample = await bt.start(bound: bound, extraArgs: extraArgs) else {
            // A detached payload may still be running. Never start the next test alongside it.
            if bt.expectedBootID != nil || r.code == "T06" {
                r.conclude(.unconfirmedStart)
            } else {
                r.interrupted("板端测试未能启动：推送 run.sh 后 "
                                 + "\(BoardTest.startupGraceSeconds) 秒内没有任何进度记录")
            }
            return nil
        }
        return sample
    }

    /// Use the exact log that ended the wait. Only T06 and T07 need the board back
    /// for independent evidence (boot_id and burn-in counters).
    static func settleOrFail(_ wait: BoardTest.WaitOutcome, requiringOnline bt: BoardTest? = nil,
                             into r: inout ItemResult) async -> String? {
        switch wait {
        case .cancelled:
            return nil
        case let .aborted(why, log):
            r.interrupted("板端报告无法继续：\(why)")
            r.evidence = [.log("板端 progress.log", log)]
        case let .stopped(why, log):
            r.interrupted(why)
            if !log.isEmpty { r.evidence = [.log("板端 progress.log", log)] }
        case let .rebooted(before, after, log, terminal):
            r.evidence = [.log("板端 boot_id", "测试前 \(before)\n重启后 \(after)"),
                          .log("板端 progress.log", log)]
            if terminal {
                r.conclude(.uncertainRebootOrder)
            } else {
                r.criteria = [.equals("意外重启", 1, 0)]
                r.conclude()
            }
        case let .statusLost(lastLog):
            r.conclude(.payloadStatusLost)
            r.evidence = [.log("板端 progress.log（主机最后读到的）", lastLog)]
        case .boardGone, .rebootStalled:
            // The item intercepts this before calling here, because reaching a verdict from it needs
            // that item's own criteria. Arriving here means a count-bounded item forgot to, and that
            // is said out loud rather than quietly filed as 未得结果.
            r.invalid("板子离线或重启，但本测试项未处理这种情况")
        case let .done(log):
            if let bt, !(await bt.settle()) {
                r.invalid("板端已完成，但 adb 未在 "
                                 + "\(Int(Thresholds.settleSeconds))s（不含休眠）内恢复，"
                                 + "读不到结果")
                r.evidence = [.log("板端 progress.log", log)]
                return nil
            }
            return log
        }
        return nil
    }

    /// Board-side directory of each long-running item, plus any evidence paths outside it.
    /// Collapses in-place terminal redraws to what each line finally said.
    ///
    /// `memtester` prints a line and then rewrites its counter in place, so twenty seconds of it
    /// archives as 24 KB holding 24 real lines and eleven thousand backspaces. Storing that as
    /// evidence would be storing terminal noise; extrapolated to twelve hours it is tens of
    /// megabytes of it.
    ///
    /// Done here, at extraction, and never at render time: what reaches the record is already what
    /// a person would have seen on the terminal.
    static func normalize(_ raw: String) -> String {
        var out: [String] = []
        var line: [Character] = []
        var cursor = 0
        func flush() { out.append(String(line)); line = []; cursor = 0 }
        for ch in raw {
            switch ch {
            case "\n": flush()
            case "\r": cursor = 0
            case "\u{8}": cursor = max(0, cursor - 1)
            default:
                if cursor < line.count { line[cursor] = ch } else { line.append(ch) }
                cursor += 1
            }
        }
        if !line.isEmpty { flush() }
        return out.joined(separator: "\n")
    }

    static func archiveSource(for code: String) -> (dir: String, extras: [String])? {
        switch code {
        case "T06": return ("\(BoardItems.boardRoot)/t06_burnin", [])
        case "T07": return ("\(BoardItems.boardRoot)/t07_suspend", [])
        // pstore is the only source of evidence for the pstore panic check.
        case "T08": return ("\(BoardItems.boardRoot)/t08_reboot",
                            ["/sys/fs/pstore/console-ramoops-0"])
        case "E05": return ("/userdata/az0x-emmc/e05_burnin", [])
        default:    return nil
        }
    }

    // MARK: - Text helpers, operating on strings only

    /// Rewrites board-side timestamps as seconds relative to the first line.
    static func relativeTimestamps(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        func epoch(_ line: String) -> Int? {
            guard let tok = line.split(whereSeparator: \.isWhitespace).first,
                  tok.count >= 10, let v = Int(tok) else { return nil }
            return v
        }
        guard let base = lines.compactMap(epoch).first else { return text }
        return lines.map { line -> String in
            guard let t = epoch(line),
                  let sp = line.firstIndex(where: \.isWhitespace) else { return line }
            return "+\(t - base)s" + line[sp...]
        }.joined(separator: "\n")
    }

    /// Removes terminal redraw control characters.
    static func sanitize(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            switch u {
            case "\u{08}":                       // backspace: erase the previous character
                if let last = out.last, last != "\n" { out.removeLast() }
            case "\n", "\t":
                out.append(u)
            default:
                if u.value >= 0x20 || u.value > 0x7F { out.append(u) }
            }
        }
        return String(out)
    }

    /// Returns the last n lines, truncating each to a readable length.
    static func tail(_ text: String, _ n: Int, maxLineLength: Int = 400) -> String {
        relativeTimestamps(sanitize(text)).components(separatedBy: .newlines).suffix(n).map { line in
            line.count <= maxLineLength
                ? line
                : String(line.prefix(maxLineLength / 2)) + " …（本行省略 "
                  + "\(line.count - maxLineLength) 字）… "
                  + String(line.suffix(maxLineLength / 2))
        }.joined(separator: "\n")
    }

    static func headTail(_ text: String, _ n: Int) -> String {
        let lines = relativeTimestamps(text)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard lines.count > n * 2 else { return lines.joined(separator: "\n") }
        return (lines.prefix(n) + ["…（省略 \(lines.count - n * 2) 行）…"]
                + lines.suffix(n)).joined(separator: "\n")
    }

    /// Anomaly list: only the lines that actually indicate an anomaly.
    static func anomalyList(_ progress: String, markers: [String]) -> String {
        var hits: [String] = []
        for line in relativeTimestamps(progress).components(separatedBy: .newlines) {
            for m in markers where RE.first("(" + m + ")", in: line) != nil {
                hits.append(line.trimmingCharacters(in: .whitespaces))
                break
            }
        }
        guard !hits.isEmpty else { return "无异常。" }
        return "```text\n" + hits.prefix(50).joined(separator: "\n")
             + (hits.count > 50 ? "\n…（共 \(hits.count) 条，此处列前 50）" : "")
             + "\n```"
    }
}

/// The T07 verdict, as a pure function that does no adb I/O.
extension BoardItems {

    struct T07Verdict {
        let validity: [Check]
        let criteria: [Check]
        let measurements: [Measurement]
        let cycles: Int
        let hasValidCounters: Bool
    }

    /// - Parameter rebooted: whether an unexpected reboot occurred.
    static func t07Verdict(progress: String, rebooted: Bool,
                           targetCycles: Int, elapsed: TimeInterval) -> T07Verdict {
        let cycles = RE.all(#"cycle (\d+)"#, in: progress).compactMap(Int.init).max() ?? 0
        // Early-stop marker: the payload writes SUSPENDFAIL and stops on the first failing cycle.
        let suspendFail = progress.contains("SUSPENDFAIL")

        // The count is the acceptance standard, so it is a criterion. Whether the board really
        // suspended, and whether it reached its own end, are facts about the run.
        let criteria: [Check] = [
            .equals("意外重启", rebooted ? 1 : 0, 0),
            .equals("挂起失败", suspendFail ? 1 : 0, 0),
            .isTrue("跑满目标周期数", cycles >= targetCycles,
                    expected: "≥ \(targetCycles) 个周期"),
        ]
        let failure = RE.first(
            #"(?:^|\n)(?:\d+ )?FAILED SUSPENDFAIL cycle=\#(cycles) (rc=\d+ fail=-?\d+)$"#, in: progress)
        let explicitFailure = cycles > 0 && failure != nil && failure != "rc=0 fail=0"

        // Zero is a valid baseline. An absent counter cannot establish a delta.
        guard let start = RE.firstInt(#"(?m)^(?:\d+ )?SUSPEND_SUCCESS start=([0-9]+)$"#, in: progress),
              let end = RE.firstInt(#"(?m)^(?:\d+ )?SUSPEND_SUCCESS end=([0-9]+)$"#, in: progress),
              end >= start else {
            let counters = Check.isTrue("挂起计数有效", false, expected: "内核起止计数完整且未回退")
            return T07Verdict(validity: explicitFailure ? [] : [counters], criteria: criteria,
                              measurements: [], cycles: cycles, hasValidCounters: false)
        }
        let actualSuspends = end - start
        // A failed first attempt can end the test before the kernel records a success.
        var validity: [Check] = []
        if !(cycles == 1 && explicitFailure) {
            validity.append(.isTrue("确实挂起过", actualSuspends > 0,
                                    expected: "内核 suspend_stats.success 递增"))
        }
        validity.append(.isTrue("挂起次数与周期数相符", cycles > 0 && actualSuspends >= cycles - 1,
                                expected: "内核计数 ≥ 周期数 − 1"))
        return T07Verdict(
            validity: validity, criteria: criteria,
            measurements: [
                .num("完成周期", Double(cycles)),
                .num("内核记录挂起次数", Double(actualSuspends)),
                .num("要求周期数", Double(targetCycles), "次"),
                .num("实际历时", elapsed.rounded(), "s"),
            ],
            cycles: cycles, hasValidCounters: true)
    }
}

/// Report tables for the long-running tests.
extension BoardItems {

    /// Whether frequency switching continued to the end of the scaling phase.
    struct ScaleContinuity {
        /// Seconds between the last switch record and PHASE_C_DONE.
        let gapAtEnd: Int
        /// Flush cadence in seconds, derived from the record intervals, used to set the tolerance.
        let flushInterval: Int
        /// Derived from the flush interval rather than hard-coded.
        var tolerance: Int { Thresholds.scaleContinuityTolerance(flushInterval: flushInterval) }
        var isContinuous: Bool { gapAtEnd >= 0 && gapAtEnd <= tolerance }
    }

    static func scaleContinuity(_ bt: BoardTest, progress: String) async -> ScaleContinuity? {
        let prog = await bt.read("scale_prog")
        let stamps = prog.components(separatedBy: .newlines).compactMap { line -> Int? in
            Int(line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "")
        }
        guard let last = stamps.last else { return nil }

        func stamp(of marker: String) -> Int? {
            for line in progress.components(separatedBy: .newlines) where line.contains(marker) {
                if let t = Int(line.split(whereSeparator: \.isWhitespace).first
                                .map(String.init) ?? "") { return t }
            }
            return nil
        }
        guard let end = stamp(of: "PHASE_C_DONE") else { return nil }

        // The flush cadence is the median of the record intervals.
        let gaps = zip(stamps, stamps.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }.sorted()
        let median = gaps.isEmpty ? 10 : gaps[gaps.count / 2]
        return ScaleContinuity(gapAtEnd: end - last, flushInterval: median)
    }

    /// Plain description of the current T06 phase.
    static func t06Phase(_ log: String, requested: Set<BurninPhase>) -> String {
        let order = BurninPhase.ordered(requested)
        for (i, phase) in order.enumerated().reversed()
        where log.contains("PHASE_\(phase.rawValue)_START") {
            return "第 \(i + 1) 段 / 共 \(order.count) 段 · \(phase.detail)"
        }
        return "正在启动"
    }

    // MARK: - Report tables

    /// Phase overview.
    static func t06Table(_ progress: String, duration: Int,
                         ran: Set<BurninPhase>) -> String {
        var rows = ["| 阶段 | 内容 | 要求时长 | 结论 |", "|---|---|---|---|"]
        for (i, phase) in BurninPhase.ordered(ran).enumerated() {
            let done = progress.contains("PHASE_\(phase.rawValue)_DONE")
            rows.append("| 第 \(i + 1) 段 | \(phase.detail) | \(fmt(duration)) "
                      + "| \(done ? "已完成" : "未完成") |")
        }
        let skipped = BurninPhase.allCases.filter { !ran.contains($0) }
        if !skipped.isEmpty {
            rows.append("")
            rows.append("本次未选：" + skipped.map(\.title).joined(separator: "、"))
        }
        return rows.joined(separator: "\n")
    }

    static func t07Table(_ progress: String, cycles: Int, target: Int) -> String {
        let failures = RE.all(#"rc=([1-9]\d*)"#, in: progress).count
        let statFails = RE.all(#"fail=([1-9]\d*)"#, in: progress).count
        let s0 = RE.firstInt(#"SUSPEND_SUCCESS start=(\d+)"#, in: progress) ?? 0
        let s1 = RE.firstInt(#"SUSPEND_SUCCESS end=(\d+)"#, in: progress) ?? s0
        return """
            | 项 | 值 |
            |---|---|
            | 完成周期数 | \(cycles) |
            | **内核记录的成功挂起次数** | **\(max(0, s1 - s0))** |
            | 要求周期数 | \(target) |
            | pm-suspend 返回非 0 的周期 | \(failures) |
            | suspend_stats fail 递增的周期 | \(statFails) |
            """
    }

    static func t08Table(boots: Int, summary: RebootTiming.Summary, target: Int) -> String {
        """
            | 项 | 值 |
            |---|---|
            | 重启次数 | \(boots) |
            | 要求重启次数 | \(target) |
            | 平均起回间隔 | \(summary.averageText) |
            | 最长起回间隔 | \(summary.longestText) |
            """
    }

    static func gapSegments(_ gaps: [RebootTiming.Gap], segments: Int = 5) -> String {
        let size = max(1, gaps.count / segments)
        var rows = ["| 区段 | 次数 | 平均起回 | 最长起回 |", "|---|---|---|---|"]
        for i in stride(from: 0, to: gaps.count, by: size) {
            let chunk = gaps[i..<min(i + size, gaps.count)]
            let part = RebootTiming.Summary(chunk)
            rows.append("| 第 \(i + 1)–\(chunk.endIndex) 次 | \(chunk.count) "
                      + "| \(part.averageText) | \(part.longestText) |")
        }
        let total = RebootTiming.Summary(gaps[...])
        rows.append("| **总计** | **\(gaps.count)** | **\(total.averageText)** | **\(total.longestText)** |")
        return rows.joined(separator: "\n")
    }

    private static func fmt(_ s: Int) -> String {
        if s >= 3600 { return "\(s / 3600) 小时" + (s % 3600 > 0 ? " \((s % 3600) / 60) 分" : "") }
        if s >= 60 { return "\(s / 60) 分" + (s % 60 > 0 ? " \(s % 60) 秒" : "") }
        return "\(s) 秒"
    }
}

/// Parser for the stressapptest summary line.
struct SatSummary: Equatable {
    var completedMB: Double = 0
    var seconds: Double = 0
    var bandwidthMBps: Double = 0
    var incidents: Int = 0
    var errors: Int = 0

    init(_ line: String) {
        // The magnitudes are large, around 4.7e8 M, so Double is used.
        if let v = RE.first(#"Completed:\s+([0-9.]+)M"#, in: line) { completedMB = Double(v) ?? 0 }
        if let v = RE.first(#"in\s+([0-9.]+)s"#, in: line) { seconds = Double(v) ?? 0 }
        if let v = RE.first(#"([0-9.]+)MB/s"#, in: line) { bandwidthMBps = Double(v) ?? 0 }
        if let v = RE.first(#"(\d+)\s+hardware incidents"#, in: line) { incidents = Int(v) ?? 0 }
        if let v = RE.first(#"(\d+)\s+errors"#, in: line) { errors = Int(v) ?? 0 }
    }
}
