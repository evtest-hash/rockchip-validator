import Foundation

/// Start, polling and settling of the long runs. Reliability model: docs/architecture.md ch3.
struct BoardTest {

    let adb: any BoardSession
    /// Board-side working directory.
    let directory: String
    let payload: String
    /// Source of monotonic time and delays for the three loops below. Production passes nothing.
    var clock: any RunClock = SystemClock()
    /// Includes the startup and final rescue reads, which can be the only sighting of a boot.
    var onProgressRead: ((String, ClosedRange<TimeInterval>) -> Void)?
    /// T07 and E05 launch one process whose PID is meaningful only on this boot.
    var expectedBootID: String?

    /// One `cat`, with the command's success kept apart from its output.
    ///
    /// A timeout or a lost transport returns no bytes, and that is not the same fact as an empty
    /// file: the polling loop must not overwrite the last good progress with it.
    struct ReadOutcome {
        let text: String
        let ok: Bool
        var bootID: String? = nil
    }

    func read(_ name: String, timeout: TimeInterval = 60) async -> String {
        (await readOutcome(name, timeout: timeout)).text
    }

    func readOutcome(_ name: String, timeout: TimeInterval = 60) async -> ReadOutcome {
        let observer = name == "progress.log" ? onProgressRead : nil
        let start = observer == nil ? 0 : clock.continuousNow
        let r = await adb.sh("cat \(directory)/\(name) 2>/dev/null", timeout: timeout)
        guard r.ok, name != "progress.log" || !r.outputTruncated else {
            return ReadOutcome(text: "", ok: false)
        }
        let text = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            observer?(text, start...clock.continuousNow)
        }
        return ReadOutcome(text: text, ok: true)
    }

    func clean() async {
        _ = await adb.sh("rm -rf \(directory); sync")
    }

    /// One adb shell per sample. A reconnected board can still have the old
    /// progress file, or no file at all. In both cases we need its current boot.
    private func progress(timeout: TimeInterval = 60) async -> ReadOutcome {
        guard expectedBootID != nil else {
            return await readOutcome("progress.log", timeout: timeout)
        }
        let path = "\(directory)/progress.log"
        let result = await adb.sh("cat /proc/sys/kernel/random/boot_id && "
            + "if [ -r \(path) ]; then cat \(path) 2>/dev/null; fi",
            timeout: min(timeout, Thresholds.progressReadTimeoutSeconds))
        guard result.ok, !result.outputTruncated,
              let split = result.stdout.firstIndex(where: \.isNewline) else {
            return ReadOutcome(text: "", ok: false)
        }
        let boot = result.stdout[..<split].trimmingCharacters(in: .whitespaces)
        let log = result.stdout[split...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ReadOutcome(text: log, ok: !boot.isEmpty, bootID: boot)
    }

    // MARK: - Start

    static let startupGraceSeconds = Thresholds.startupGraceSeconds

    /// Pushes the payload and launches it detached under setsid. adb may disconnect afterwards.
    ///
    /// `bound` is the payload's own primary limit in whatever unit that payload counts in: seconds
    /// for T06, cycles for T07 and T08, equivalent full-device writes for E05. It was called
    /// `durationSeconds` while three of the four happened to be seconds, which E05 already
    /// contradicted.
    func start(bound: Int, extraArgs: String = "") async -> ReadOutcome? {
        _ = await adb.sh("mkdir -p \(directory)")
        guard await adb.writeFile(payload, to: "\(directory)/run.sh") else { return nil }
        // bash is invoked explicitly rather than relying on the shebang, which `sh run.sh` ignores.
        _ = await adb.sh("setsid bash \(directory)/run.sh \(bound) \(extraArgs) "
                       + ">/dev/null 2>&1 &", timeout: 30)

        // No `meta` file: it existed only to tell one run's leftovers from another's, which mattered
        // only for taking a run over. Nothing is taken over now — a re-open starts from scratch, and
        // the preceding flash guarantees the board is clean — so there is nothing to disambiguate.

        // Wait for the first progress record, which is the evidence that the script started.
        let began = clock.now
        while !Task.isCancelled,
              !clock.elapsed(since: began, exceeds: Double(Self.startupGraceSeconds)) {
            let sample = await progress()
            if sample.ok && (!sample.text.isEmpty || sample.bootID != expectedBootID) { return sample }
            await clock.sleep(seconds: 1)
        }
        return nil
    }

    // MARK: - Terminal markers

    /// Markers a payload writes as the last line of progress.log. Contract: architecture.md ch3.
    static let abortedMarker = "ABORTED"
    static let failedMarker = "FAILED"

    /// Classifies progress.log by its terminal marker, or nil while the run is still going.
    ///
    /// Every payload writes through one helper that prefixes an epoch, so a line reads
    /// `<epoch> MARKER <reason…>` and the marker is a whole word at the front of the message.
    /// Matching that position rather than anywhere in the line removes a whole class of mistake:
    /// a completion word quoted inside an abort reason, or a future incident line that happens to
    /// contain a marker as a substring, can no longer end the run. Scanning backwards means a
    /// trailing blank or a stray line cannot hide the terminal either. Silence is never an ending —
    /// a payload always says so in writing.
    private static func classifyTerminal(_ progressLog: String, doneMarker: String) -> WaitOutcome? {
        // Most polls have no marker. Avoid splitting thousands of lines on each one.
        guard progressLog.contains(doneMarker) || progressLog.contains(failedMarker)
                || progressLog.contains(abortedMarker) else { return nil }
        for line in progressLog.components(separatedBy: .newlines).reversed() {
            // The epoch, then the message; a malformed line without the epoch still classifies.
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let marker = words.prefix(2).last(where: { $0 == abortedMarker
                                                          || $0 == failedMarker
                                                          || $0 == doneMarker })
            else { continue }
            guard marker == abortedMarker else { return .done(progressLog) }
            let reason = words.drop(while: { $0 != abortedMarker }).dropFirst()
            return .aborted(reason.isEmpty ? abortedMarker : reason.joined(separator: " "),
                            log: progressLog)
        }
        return nil
    }

    // MARK: - How long the host waits

    /// How the host decides it has waited long enough.
    ///
    /// Each item interprets the outcome using its own acceptance criteria.
    enum Patience {
        /// The payload stops itself at a declared duration, so the host can name a wall clock:
        /// that duration, plus settling and slack. T06 is the only item that works this way, and
        /// only because a duration is what it was told to run for.
        case untilDeclaredDuration(TimeInterval, bootID: String)

        /// Bounded by a count. Only T08 also has a limit on each individual interval.
        ///
        /// The closure answers `true` still set up to run, `false` definitely not, and nil when the
        /// board cannot be asked at all — which is most of the time, because suspending and
        /// rebooting is precisely what these items do.
        case whileTestIsRunning(() async -> Bool?)
    }

    /// Wall clock for a duration-bounded item: what it declared, plus settling, plus slack.
    ///
    /// Reaching it is not a statement about the board — it says only that no result arrived. It
    /// cannot false-fail a working board: such a payload self-terminates at its declared duration,
    /// so a live board has written a terminal marker long before.
    static func budget(wallClock: Int, phases: Int = 1) -> TimeInterval {
        Double(wallClock * max(1, phases))
            + Thresholds.settleSeconds
            + Thresholds.longRunMarginSeconds
    }

    // MARK: - Is the test still running

    /// Whether the board still holds the process that was started for this item.
    ///
    /// The payload records its own pid; a pid that no longer has a `/proc` entry means the script is
    /// gone — killed, crashed, or ended without writing a terminal marker. That is a fact about the
    /// test, available at once, and it replaces waiting out a clock to discover the same thing.
    func payloadAlive() async -> Bool? {
        let pid = await read("pid", timeout: Thresholds.livenessProbeTimeoutSeconds)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // No pid yet is not evidence of anything: the script may not have written it.
        guard !pid.isEmpty, pid.allSatisfy(\.isNumber) else { return nil }
        // Print an answer explicitly, so a command that could not run is not read as "gone".
        let r = await adb.sh("[ -d /proc/\(pid) ] && echo yes || echo no",
                             timeout: Thresholds.livenessProbeTimeoutSeconds)
        guard r.ok else { return nil }
        switch r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "yes": return true
        case "no":  return false
        default:    return nil
        }
    }

    /// Whether T08's reboot service is still installed and has not disarmed itself.
    ///
    /// nil when the probe itself could not run. The caller must not turn that into "the test
    /// stopped": a probe caught by the reboot is exactly what a 2 s poll now samples every cycle.
    func rebootServiceArmed(initd: String) async -> Bool? {
        let r = await adb.sh("[ -x \(initd) ] && [ ! -f \(directory)/stop ] && echo yes || echo no",
                             timeout: Thresholds.livenessProbeTimeoutSeconds)
        guard r.ok, !r.outputTruncated else { return nil }
        switch r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "yes": return true
        case "no":  return false
        default:    return nil
        }
    }

    // MARK: - Polling

    /// Outcome of waiting. Each case says who decided and on what evidence.
    enum WaitOutcome: Equatable {
        /// The payload reached its own end. Hand it to the verdict — this covers a run that
        /// completed and one that stopped early on a defect it found; both have an answer.
        case done(String)
        /// The payload said it could not continue, and why. Never a verdict on the material.
        case aborted(String, log: String)
        /// The board is reachable but the test is no longer set up to run, and no terminal marker
        /// was written. Says only that no result arrived — never anything about the material,
        /// because a payload that stopped running is a payload bug.
        case stopped(String, log: String)
        /// The board went off the bus and did not come back. Carries the last progress this host
        /// saw, so the item can still reach a verdict from it.
        ///
        /// T06 can establish loss of contact, not its cause. Each item supplies its own criterion.
        case boardGone(away: TimeInterval, lastLog: String)
        case rebootStalled(minimum: TimeInterval, log: String)
        case rebooted(before: String, after: String, log: String, terminal: Bool = false)
        case statusLost(lastLog: String)
        /// The operator left.
        case cancelled
    }

    /// Waits for the board to say it is finished.
    ///
    /// T07 and E05 require progress or a live process on the original boot.
    /// T08 may time out a single reboot only when its interval is known.
    ///
    /// - Parameter onOffline: called each poll the board cannot be reached, with how long it has
    ///   been absent. Without it the console goes silent exactly when the operator most needs to
    ///   know whether the board is rebooting or dead.
    /// - Parameter stalledReboot: how long a T08 log is known to have stopped changing.
    /// - Parameter readTimeout: how long one progress read may take. T07/T08 pass a short one,
    ///   because a read caught by the reboot must not outlast the windows the poll is there to see.
    func waitDone(initialLog: ReadOutcome? = nil, doneMarker: String,
                  pollSeconds: Int = 15,
                  readTimeout: TimeInterval = 60,
                  patience: Patience,
                  stalledReboot: (() -> TimeInterval?)? = nil,
                  onTick: ((String) -> Void)? = nil,
                  onOffline: ((TimeInterval) -> Void)? = nil) async -> WaitOutcome {
        let verifyStatus = expectedBootID != nil || stalledReboot != nil
        var lastSeen = ""
        var lastLog: String {
            if verifyStatus, lastSeen.isEmpty { return initialLog?.text ?? "" }
            return lastSeen
        }
        func outcome(_ sample: ReadOutcome) -> WaitOutcome? {
            let terminal = Self.classifyTerminal(sample.text, doneMarker: doneMarker)
            if let original = expectedBootID, let boot = sample.bootID, boot != original {
                // A terminal line first seen on a new boot cannot establish which came first.
                return .rebooted(before: original, after: boot,
                                 log: sample.text.isEmpty ? lastLog : sample.text,
                                 terminal: terminal != nil)
            }
            return terminal
        }
        // A fast failure can already be present in the startup read.
        if !Task.isCancelled, let initialLog, let terminal = outcome(initialLog) {
            // Preserve T06's first boot check, even for an immediate ABORTED.
            if case let .untilDeclaredDuration(_, original) = patience {
                let boot = await currentBootID(timeout: Thresholds.livenessProbeTimeoutSeconds)
                if !boot.isEmpty && boot != original {
                    return .rebooted(before: original, after: boot, log: initialLog.text)
                }
            }
            if initialLog.bootID == expectedBootID { onTick?(initialLog.text) }
            return terminal
        }
        // Monotonic, so the host sleeping does not consume a duration-bounded item's time.
        let began = clock.now
        var awaySince: TimeInterval?
        var unverifiedSince: TimeInterval?
        var confirmBurnIn = false

        while !Task.isCancelled {
            var giveUp: String?
            var stalled: TimeInterval?

            let listed = await adb.onlineStatus(timeout: 30)
            var online = listed == true
            if online, case let .untilDeclaredDuration(_, original) = patience {
                // A reboot can fit entirely between two polls. Check even if adb never
                // reported a disconnect, before trusting any surviving progress.log.
                let boot = await currentBootID(timeout: Thresholds.livenessProbeTimeoutSeconds)
                online = !boot.isEmpty
                if online && boot != original {
                    return .rebooted(before: original, after: boot, log: lastSeen)
                }
            }
            var confirmed = false
            if online {
                awaySince = nil
                let probe = await progress(timeout: readTimeout)
                if probe.ok {
                    let log = probe.text
                    if let terminal = outcome(probe) {
                        if probe.bootID == expectedBootID { onTick?(log) }
                        return terminal
                    }
                    onTick?(log)
                    // A log unchanged since startup can already span the T08 limit.
                    let minimum = log.isEmpty ? nil : stalledReboot?()
                    let usable = !verifyStatus || !log.isEmpty
                    let counting = usable && log != lastSeen
                    if usable { lastSeen = log }
                    if counting && minimum == nil {
                        confirmed = true
                    } else if case let .whileTestIsRunning(stillRunning) = patience,
                              let running = await stillRunning() {
                        if !running {
                            giveUp = "板端测试已不在运行，且没有写出结论"
                        } else {
                            stalled = minimum
                            confirmed = stalledReboot == nil || usable
                        }
                    }
                }
                // A timeout while checking the PID is inconclusive. Retry on the next poll.
                if confirmBurnIn, let alive = await payloadAlive() {
                    confirmBurnIn = false
                    if !alive { giveUp = "重新连接后拷机脚本已停止，且没有写出结论" }
                }
            } else if verifyStatus && listed == nil {
                // A failed enumeration cannot establish continuous physical absence.
                awaySince = nil
            } else {
                if case .untilDeclaredDuration = patience { confirmBurnIn = true }
                let away = awaySince ?? clock.now
                awaySince = away
                onOffline?(clock.now - away)
                if clock.elapsed(since: away, exceeds: Double(Thresholds.maxOfflineSeconds)) {
                    return .boardGone(away: clock.now - away, lastLog: lastLog)
                }
            }
            if case let .untilDeclaredDuration(limit, _) = patience,
               clock.elapsed(since: began, exceeds: limit) {
                giveUp = "等待 \(Self.spell(limit)) 后板端仍未给出结论"
            }

            if giveUp != nil || stalled != nil {
                // T08 can write STOP or PANIC during the liveness check. Read once
                // more, keeping a terminal record even if the board then disappears.
                let timeout = stalled == nil ? 60 : readTimeout
                let sample = await adb.isOnline ? await progress(timeout: timeout) : nil
                if let sample, sample.ok, let terminal = outcome(sample) { return terminal }
                if let stalled {
                    if let sample, sample.ok, sample.text == lastSeen {
                        return .rebootStalled(minimum: stalled, log: sample.text)
                    }
                    // A new boot, or an inconclusive read, must not end the run.
                    confirmed = false
                    if let sample, sample.ok, !sample.text.isEmpty {
                        lastSeen = sample.text
                        onTick?(sample.text)
                        confirmed = true
                    }
                } else if let giveUp, expectedBootID == nil || sample?.ok == true {
                    let last = sample?.text ?? ""
                    return .stopped(last.isEmpty ? giveUp + "，也读不到板端进度" : giveUp, log: last)
                }
            }

            // A brief enumeration without a usable shell cannot reset this clock.
            if verifyStatus && !confirmed {
                let since = unverifiedSince ?? clock.now
                unverifiedSince = since
                if clock.elapsed(since: since, exceeds: Double(Thresholds.maxOfflineSeconds)) {
                    return .statusLost(lastLog: lastLog)
                }
            } else {
                unverifiedSince = nil
            }
            await clock.sleep(seconds: Double(pollSeconds))
        }
        return .cancelled
    }

    /// A span an operator reads. Now that the host follows the board's pace, these run from seconds
    /// to days, so the unit is chosen rather than fixed at hours.
    static func spell(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return "\(total / 60) 分钟" }
        let h = total / 3600, m = (total % 3600) / 60
        return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时"
    }

    // MARK: - Settling

    /// Waits for adb to return before reading final results.
    func settle(timeout: TimeInterval = Thresholds.settleSeconds) async -> Bool {
        await adb.waitOnline(timeout: timeout, clock: clock)
    }

    /// Whether the board rebooted unexpectedly during the test.
    func rebooted(since before: String) async -> Bool? {
        guard !before.isEmpty else { return nil }
        let after = await currentBootID()
        guard !after.isEmpty else { return nil }
        return before != after
    }

    /// Retrieves raw board-side log files.
    func fetch(_ names: [String]) async -> [String: String] {
        var got: [String: String] = [:]
        for n in names {
            let txt = await adb.line("cat \(directory)/\(n) 2>/dev/null", timeout: 90)
            if !txt.isEmpty { got[n] = txt }
        }
        return got
    }

    /// The board's boot_id, used to detect an unexpected reboot during a test.
    func currentBootID(timeout: TimeInterval = 60) async -> String {
        let result = await adb.sh("cat /proc/sys/kernel/random/boot_id", timeout: timeout)
        guard result.ok, !result.outputTruncated else { return "" }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
