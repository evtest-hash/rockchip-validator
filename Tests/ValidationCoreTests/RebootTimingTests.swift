import XCTest
@testable import ValidationCore

final class RebootTimingTests: XCTestCase {
    private let path = "/userdata/az0x-ddr/t08_reboot/progress.log"
    private let first = "1000 INSTALLED\n1000 boot 1"

    /// Each sample adds lines to the cumulative file at the given host time.
    /// nil means offline, "" means a successful read of the same log.
    private func replay(_ target: Int, _ samples: [(TimeInterval, String?)],
                        initial: String? = nil, serial: String = "board") async -> ItemResult {
        let board = ScriptedBoardSession(serial: serial)
        board.files[path] = initial ?? first
        board.answers = [("[ -x /etc/init.d/", "yes"), ("echo manual >", ""),
                         ("[ -f /etc/init.d/", "yes"), ("pstore/console-ramoops-0", "panic")]
        let clock = SimClock()
        var i = 0
        let file = path
        board.online = { [weak board] in
            guard i < samples.count else { return true }
            let (time, addition) = samples[i]
            i += 1
            clock.advance(by: time - clock.now)
            guard let addition else { return false }
            if !addition.isEmpty { board?.files[file]?.append("\n" + addition) }
            return true
        }
        let items = BoardItems(adb: board, soc: .rk3576, channels: 4,
                               busBitsPerChannel: 16, clock: clock)
        let result = await items.runT08(targetBoots: target)
        XCTAssertTrue(board.log.contains { $0.hasPrefix("echo manual >") })
        XCTAssertTrue(result.validity.contains { $0.name == "已移除自启重启服务" && $0.passed })
        XCTAssertTrue(board.unmatched.isEmpty)
        return result
    }

    func testBoardTimesCanJump498SecondsGoBackOrStandStill() async {
        let r = await replay(3, [(2, ""), (18, ""), (20, "1498 boot 2"),
                                 (40, "900 boot 3"), (70, "900 STOP target=3")])
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertEqual(r.measurements.prefix(3).map(\.value.display), ["3", "23 s", "30 s"])
        XCTAssertEqual(r.criteria.first { $0.name == "最长起回间隔" }?.actual, "30s")
        XCTAssertTrue(r.evidence[1].body.contains("第 3–3 次 | 1 | 30s | 30s"))
    }

    func testMissedBootHasNoInventedIndividualTime() async throws {
        let log = first + "\n1020 boot 2\n1040 boot 3"
        let timing = RebootTiming(target: 3, start: 0)
        timing.observe(first, during: 0...0)
        timing.observe(log, during: 39...40)
        let final = log + "\n1060 STOP target=3"
        timing.observe(final, during: 60...60)
        let gaps = try XCTUnwrap(timing.gaps(for: final))
        XCTAssertEqual(gaps.map(\.observed), [nil, nil, 20])
        XCTAssertEqual(gaps.map(\.bounds), [0...40, 0...40, 0...60])

        let r = await replay(3, [(4, nil), (40, "1020 boot 2\n1040 boot 3"),
                                 (42, ""), (60, "1060 STOP target=3")])
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertEqual(r.measurements.first?.value.display, "3")
        XCTAssertTrue(r.evidence.last?.body.contains("漏采 1 个启动标记（boot 2）") == true)
        XCTAssertTrue(r.evidence[1].body.contains("第 1–1 次 | 1 | — |"))
    }

    func testMultipleMissesAndMissedBaseline() async {
        let r = await replay(3, [(60, "1000 boot 1\n1020 boot 2\n1040 boot 3"),
                                (80, "1060 STOP target=3")], initial: "1000 INSTALLED")
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertEqual(r.measurements[1].value.display, "—")
        XCTAssertTrue(r.evidence.last?.body.contains("漏采 2 个启动标记") == true)
    }

    func testUncertainSpanDoesNotCondemnMaterial() async {
        let r = await replay(3, [(340, "1020 boot 2\n1040 boot 3"), (360, "1060 STOP target=3")])
        guard case .invalid(let reason) = r.execution else { return XCTFail("expected invalid") }
        XCTAssertTrue(reason.contains("300s"))
        XCTAssertNil(r.verdict)
        XCTAssertFalse(r.allChecks.contains { !$0.passed })
        XCTAssertEqual(r.measurements.first?.value.display, "3")
    }

    func testBoundaryAndReadLatency() async throws {
        let pass = await replay(1, [(299, "1020 STOP target=1")])
        XCTAssertEqual(pass.verdict, .passed)
        let ambiguous = await replay(1, [(300, "1020 STOP target=1")])
        XCTAssertNil(ambiguous.verdict)
        XCTAssertEqual(ambiguous.measurements[2].value.display, "0–300s（采样范围）")

        let timing = RebootTiming(target: 1, start: 0)
        timing.observe(first, during: 0...2)
        timing.observe(first, during: 301...305)
        XCTAssertNil(timing.stalledInterval) // Only 299 s are certain.
        let end = first + "\n1001 STOP target=1"
        timing.observe(end, during: 306...310)
        let gaps = try XCTUnwrap(timing.gaps(for: end))
        XCTAssertEqual(gaps.first?.bounds, 299...310)
    }

    func testConfirmedSlowFirstMiddleAndFinalRebootFail() async {
        for slow in 1...3 {
            var samples: [(TimeInterval, String?)] = []
            var time = 0.0
            for i in 1...3 {
                if i == slow { samples.append((time + 300, "")) }
                time += i == slow ? 302 : 20
                samples.append((time, i == 3 ? "1000 STOP target=3" : "1000 boot \(i + 1)"))
            }
            let r = await replay(3, samples)
            XCTAssertTrue(r.condemnsMaterial)
            XCTAssertEqual(r.criteria.first { !$0.passed }?.name, "最长起回间隔")
        }
    }

    func testStalledFirstMiddleAndFinalRebootStopAtTheConfirmedLimit() async {
        for stalled in 1...3 {
            let board = ScriptedBench.board()
            let clock = SimClock()
            board.files[path] = first
            board.answers.append(("[ -x /etc/init.d/", "yes"))
            board.online = { [weak board] in
                if clock.now == 20, stalled > 1 { board?.files[self.path]?.append("\n1498 boot 2") }
                if clock.now == 40, stalled > 2 { board?.files[self.path]?.append("\n900 boot 3") }
                if clock.now >= 900 { board?.files[self.path]?.append("\n1900 ABORTED TEST_LIMIT") }
                return true
            }
            let r = await BoardItems(adb: board, soc: .rk3576, channels: 4,
                                     busBitsPerChannel: 16, clock: clock).runT08(targetBoots: 3)
            XCTAssertEqual(clock.now, 300 + Double(stalled - 1) * 20)
            XCTAssertTrue(r.condemnsMaterial)
            XCTAssertEqual(r.criteria.first { !$0.passed }?.name, "最长起回间隔")
            XCTAssertEqual(r.criteria.first { !$0.passed }?.actual, "≥300s")
            XCTAssertEqual(r.measurements.first { $0.name == "重启次数" }?.value.display, "\(stalled - 1)")
            XCTAssertFalse(r.measurements.contains { $0.name == "最后一次离线" })
            XCTAssertTrue(r.evidence.contains { $0.body.contains("boot \(stalled)") })
            XCTAssertTrue(r.validity.contains { $0.name == "已移除自启重启服务" && $0.passed })
            XCTAssertEqual(board.log.filter { $0.hasPrefix("echo manual >") }.count, 1)
        }
    }

    func testStallConfirmationHonorsTheBoardsLastWord() async {
        let panic = await replay(1, [(2, ""), (300, ""), (302, "1302 FAILED PANIC")])
        XCTAssertTrue(panic.criteria.contains { $0.name == "pstore panic" && !$0.passed })
        let abort = await replay(1, [(2, ""), (300, ""), (302, "1302 ABORTED setup")])
        guard case .interrupted = abort.execution else { return XCTFail("Expected ABORTED") }
        let stopped = await replay(1, [(2, ""), (300, ""), (302, "1302 STOP target=1")])
        XCTAssertTrue(stopped.condemnsMaterial)
        XCTAssertEqual(stopped.measurements.first?.value.display, "1")

        // The first interval is slow, but a new boot during the extra read is real progress.
        let moved = await replay(2, [(2, ""), (300, ""), (302, "1302 boot 2"), (321, "1321 STOP target=2")])
        XCTAssertTrue(moved.condemnsMaterial)
        XCTAssertEqual(moved.measurements.first?.value.display, "2")
    }

    func testInstallationAndUnreliableCountersDoNotProveAStall() async {
        let waiting = await replay(1, [(2, ""), (400, ""), (420, "1420 boot 1"), (440, "1440 STOP target=1")],
                                   initial: "1000 INSTALLED")
        XCTAssertEqual(waiting.verdict, .passed)
        for suffix in ["1020 boot 3", "1020 boot 2\n1040 boot 2", "1020 boot 2\n1040 boot 1", "1020 boot ?"] {
            let r = await replay(3, [(20, suffix), (320, ""), (322, ""), (900, "1900 ABORTED TEST_LIMIT")])
            XCTAssertNil(r.verdict)
            guard case .invalid = r.execution else { return XCTFail("Still waiting for \(suffix)") }
            XCTAssertTrue(r.evidence.contains { $0.body.contains(suffix) })
        }
    }

    func testStallRequiresACompleteConfirmationRead() async {
        let truncated = ShellResult(exitCode: 0, stdout: first, stderr: "", duration: 0,
                                    timedOut: false, cancelled: false, outputTruncated: true)
        for failure in [ScriptedBoardSession.timedOut(), truncated] {
            let board = ScriptedBench.board()
            let clock = SimClock()
            board.files[path] = first
            board.answers.append(("[ -x /etc/init.d/", "yes"))
            var checks = 0
            board.online = { [weak board] in
                if clock.now == 300 {
                    checks += 1
                    if checks == 2 { board?.shellFailures = [(self.path, failure)] }
                } else if clock.now > 300 {
                    board?.shellFailures = []
                    board?.files[self.path] = self.first + "\n1302 FAILED PANIC"
                }
                return true
            }
            let r = await BoardItems(adb: board, soc: .rk3576, channels: 4,
                                     busBitsPerChannel: 16, clock: clock).runT08(targetBoots: 1)
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(r.criteria.first { !$0.passed }?.name, "pstore panic")
            XCTAssertTrue(r.validity.contains { $0.name == "已移除自启重启服务" && $0.passed })
        }
    }

    func testStallDoesNotHideFailedCleanup() async {
        let board = ScriptedBench.board()
        let clock = SimClock()
        board.files[path] = first
        board.answers.append(("[ -x /etc/init.d/", "yes"))
        let timeout = ShellResult(exitCode: 0, stdout: "yes", stderr: "", duration: 60,
                                  timedOut: true, cancelled: false, outputTruncated: false)
        board.shellFailures = [("[ -f /etc/init.d/", timeout)]
        board.online = { [weak board] in
            if clock.now >= 900 { board?.files[self.path] = "1900 ABORTED TEST_LIMIT" }
            return true
        }
        let r = await BoardItems(adb: board, soc: .rk3576, channels: 4,
                                 busBitsPerChannel: 16, clock: clock).runT08(targetBoots: 1)
        XCTAssertNil(r.verdict)
        XCTAssertTrue(r.criteria.contains { $0.name == "最长起回间隔" && !$0.passed })
        XCTAssertTrue(r.detail?.contains("未能确认移除") == true)
        XCTAssertEqual(board.log.filter { $0.hasPrefix("echo manual >") }.count, 10)
    }

    func testUnusableShellCannotProveAStall() async {
        await checkUnverifiedStatus(path, failure: ScriptedBoardSession.timedOut())
    }

    func testTruncatedServiceStateCannotProveAStall() async {
        let partial = ShellResult(exitCode: 0, stdout: "yes", stderr: "", duration: 0,
                                  timedOut: false, cancelled: false, outputTruncated: true)
        await checkUnverifiedStatus("[ -x /etc/init.d/", failure: partial)
    }

    private func checkUnverifiedStatus(_ command: String, failure: ShellResult) async {
        let board = ScriptedBench.board()
        let clock = SimClock()
        board.files[path] = first
        board.online = { [weak board] in
            if clock.now >= 900 {
                board?.shellFailures = []
                board?.files[self.path]?.append("\n1900 ABORTED TEST_LIMIT")
            } else if clock.now > 0 {
                board?.shellFailures = [(command, failure)]
            }
            return true
        }
        let r = await BoardItems(adb: board, soc: .rk3576, channels: 4,
                                 busBitsPerChannel: 16, clock: clock).runT08(targetBoots: 1)
        // First failed probe at 2 s. At 302 s exactly 300 s have elapsed.
        XCTAssertEqual(clock.now, 304)
        XCTAssertTrue(board.log.contains { $0.contains(command) })
        XCTAssertNil(r.verdict)
        XCTAssertTrue(r.detail?.contains("300s") == true)
        XCTAssertTrue(r.validity.contains { $0.name == "已移除自启重启服务" && $0.passed })
    }

    func testInvalidBoardRecordsCannotBeRecoveredByPolling() async {
        for lines in ["1020 boot 3", "1020 boot 2\n1040 boot 2", "1020 boot 2\n1040 boot 1"] {
            let r = await replay(3, [(20, lines), (60, "1060 STOP target=3")])
            guard case .invalid = r.execution else { return XCTFail(lines) }
            XCTAssertNil(r.verdict)
        }
        let wrong = await replay(1, [(20, "1020 STOP target=2")])
        XCTAssertNil(wrong.verdict)
    }

    func testARegressedCounterIsInvalidEvenIfTheFinalFileLooksComplete() {
        let timing = RebootTiming(target: 2, start: 0)
        let second = first + "\n1020 boot 2"
        timing.observe(first, during: 0...0)
        timing.observe(second, during: 20...20)
        timing.observe(first, during: 22...22)
        let final = second + "\n1040 STOP target=2"
        timing.observe(final, during: 40...40)
        XCTAssertNil(timing.gaps(for: final))
    }

    func testFinalRebootChecksPstoreBeforeStop() async throws {
        // Exercise only the init service's decision, excluding service installation and reboot.
        let script = try XCTUnwrap(BundledTools.payload("t08_reboot.sh"))
        let start = try XCTUnwrap(script.range(of: "  c=$(("))
        let end = try XCTUnwrap(script.range(of: "  echo \"$(date +%s) boot "))
        let decision = script[start.lowerBound..<end.lowerBound]
            .replacingOccurrences(of: "/sys/fs/pstore/console-ramoops-0", with: "./pstore")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (pstore, expected) in [("Kernel panic", "FAILED PANIC"),
                                   ("panic\nRestarting system", "STOP target=1")] {
            let result = await Shell.run("/bin/sh", ["-c", """
            cd "$1" || exit 1
            D=. TARGET=1
            : > progress.log
            echo 1 > cnt
            echo "$2" > pstore
            ( \(decision) )
            tail -1 progress.log
            """, "test", dir.path, pstore])
            XCTAssertTrue(result.ok, result.stderr)
            XCTAssertTrue(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                .hasSuffix(" " + expected), result.stdout)
        }
    }

    func testPanicWithoutStopStillFails() async {
        let r = await replay(3, [(20, "1020 FAILED PANIC")])
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertTrue(r.evidence.contains { $0.title.contains("pstore") && $0.body == "panic" })
    }

    func testFailedOrTruncatedReadsDoNotAdvanceTheWindow() async {
        let clock = SimClock()
        let board = ScriptedBoardSession()
        board.files[path] = first
        let timing = RebootTiming(target: 1, start: 0)
        let bt = BoardTest(adb: board, directory: "/userdata/az0x-ddr/t08_reboot",
                           payload: "", clock: clock, onProgressRead: timing.observe)
        _ = await bt.read("progress.log")
        clock.advance(by: 301)
        let partial = ShellResult(exitCode: 0, stdout: first, stderr: "", duration: 0,
                                  timedOut: false, cancelled: false, outputTruncated: true)
        for failure in [ScriptedBoardSession.timedOut(), partial] {
            board.shellFailures = [("cat \(path)", failure)]
            let read = await bt.readOutcome("progress.log")
            XCTAssertFalse(read.ok)
        }
        clock.advance(by: 2)
        board.shellFailures = []
        board.files[path] = first + "\n1000 STOP target=1"
        let log = await bt.read("progress.log")
        XCTAssertEqual(timing.gaps(for: log)?.first?.bounds, 0...303)
    }

    func testRescueReadSuppliesTheFinalStop() async {
        let board = ScriptedBench.board()
        let clock = SimClock()
        board.files[path] = first
        board.answers.append(("[ -x /etc/init.d/", "no"))
        board.advance = { b, _ in
            if b.log.last?.hasPrefix("[ -x ") == true {
                clock.advance(by: 18)
                b.files[self.path]?.append("\n1498 STOP target=1")
            }
        }
        board.online = { [weak board] in
            if board?.files[self.path]?.contains("STOP") == true {
                clock.advance(by: 400)
                board?.shellFailures = [(self.path, ScriptedBoardSession.timedOut())]
            }
            return true
        }
        let items = BoardItems(adb: board, soc: .rk3576, channels: 4,
                               busBitsPerChannel: 16, clock: clock)
        let r = await items.runT08(targetBoots: 1)
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertTrue(board.log.contains { $0.hasPrefix("echo manual >") })
        XCTAssertEqual(r.measurements.last { $0.name == "最长起回间隔" }?.value.display, "20 s")
    }

    func testLostBoardKeepsFailureEvidenceAndCleanupWarning() async {
        let board = ScriptedBench.board()
        board.files[path] = first
        board.online = { false }
        board.shellFailures = [("[ -f /etc/init.d/", ScriptedBoardSession.timedOut())]
        let r = await BoardItems(adb: board, soc: .rk3576, channels: 4, busBitsPerChannel: 16,
                                 clock: SimClock()).runT08(targetBoots: 3)
        XCTAssertTrue(r.criteria.contains { $0.name == "最长起回间隔" && !$0.passed })
        XCTAssertNil(r.verdict)
        XCTAssertTrue(r.detail?.contains("未能确认移除") == true)
    }

    func testInterleavedBoardsKeepIndependentClocks() async {
        async let fast = replay(1, [(20, "1020 STOP target=1")], serial: "A")
        async let slow = replay(1, [(301, ""), (303, "1020 STOP target=1")], serial: "B")
        let (a, b) = await (fast, slow)
        XCTAssertEqual(a.verdict, .passed)
        XCTAssertTrue(b.condemnsMaterial)
    }
}
