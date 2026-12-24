import XCTest
@testable import ValidationCore

final class TerminalLogTests: XCTestCase {
    // Startup sees work in progress. The next read gets the terminal line exactly once.
    private func finishOnce(_ board: ScriptedBoardSession, path: String, log: String) {
        board.files[path] = String(log.prefix { $0 != "\n" })
        board.advance = { b, _ in
            guard b.log.last?.contains("cat \(path) ") == true else { return }
            if b.files[path] == log {
                b.shellFailures.append((path, ScriptedBoardSession.timedOut()))
            } else {
                b.files[path] = log
            }
        }
    }

    private func items(_ board: ScriptedBoardSession) -> BoardItems {
        BoardItems(adb: board, soc: .rk3576, channels: 4, busBitsPerChannel: 16, clock: SimClock())
    }

    func testBurnInChecksTheBootEvenWhenStartupAlreadySawAnAbort() async {
        let board = ScriptedBench.board()
        let path = "/userdata/az0x-ddr/t06_burnin/progress.log"
        board.files[path] = "1000 ABORTED setup"
        board.advance = { b, _ in
            if b.log.last?.contains(path) == true {
                b.files["/proc/sys/kernel/random/boot_id"] = "new-boot"
            }
        }
        let result = await items(board).runT06()
        XCTAssertTrue(result.condemnsMaterial)
        XCTAssertTrue(result.criteria.contains { $0.name == "意外重启" && !$0.passed })
        XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 1)
    }

    func testBurnInKeepsTheObservedFailureAndStillChecksEvidence() async {
        let path = "/userdata/az0x-ddr/t06_burnin/progress.log"
        for missingEvidence in [false, true] {
            let board = ScriptedBench.board(t06Defect: true)
            let log = ScriptedBench.t06Log(defect: true)
            finishOnce(board, path: path, log: log)
            if missingEvidence { board.files.removeValue(forKey: "/userdata/az0x-ddr/t06_burnin/scale_ok") }
            let result = await items(board).runT06()
            if missingEvidence {
                XCTAssertNil(result.verdict)
                XCTAssertTrue(result.detail?.contains("成功切频次数") == true)
            } else {
                XCTAssertTrue(result.condemnsMaterial)
            }
            XCTAssertTrue(result.evidence.contains { $0.body == log })
            XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 2)
        }
    }

    func testSuspendRequiresBothKernelCountersForCompletion() async {
        let path = "/userdata/az0x-ddr/t07_suspend/progress.log"
        let cases: [(String?, String?)] = [
            (nil, "102"), ("", "102"), ("0bad", "102"),
            ("0", nil), ("0", "2bad"), ("102", "100")
        ]
        for (start, end) in cases {
            let board = ScriptedBench.board()
            let log = [start.map { "1000 SUSPEND_SUCCESS start=\($0)" },
                       "1015 cycle 1 rc=0 fail=0", "1030 cycle 2 rc=0 fail=0",
                       end.map { "1030 SUSPEND_SUCCESS end=\($0)" },
                       "1030 ALLDONE 2"].compactMap { $0 }.joined(separator: "\n")
            board.files[path] = log
            let r = await items(board).runT07(targetCycles: 2)
            XCTAssertNil(r.verdict, log)
            guard case .invalid = r.execution else { return XCTFail(log) }
            XCTAssertTrue(r.evidence.contains { $0.body == log })
            XCTAssertFalse(r.measurements.contains { $0.name == "内核记录挂起次数" })
        }
    }

    func testMissingEndCounterDoesNotHideExplicitSuspendFailure() async {
        let board = ScriptedBench.board()
        board.files["/userdata/az0x-ddr/t07_suspend/progress.log"] = """
        1000 SUSPEND_SUCCESS start=3
        1015 cycle 1 rc=1 fail=0
        1015 FAILED SUSPENDFAIL cycle=1 rc=1 fail=0
        """
        let r = await items(board).runT07(targetCycles: 2)
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertTrue(r.detail?.contains("挂起失败") == true)
        XCTAssertFalse(r.measurements.contains { $0.name == "内核记录挂起次数" })
    }

    func testSuspendKeepsTheObservedFailure() async {
        let board = ScriptedBench.board()
        let path = "/userdata/az0x-ddr/t07_suspend/progress.log"
        finishOnce(board, path: path, log: """
        1000 SUSPEND_SUCCESS start=3
        1015 cycle 1 rc=0 fail=0
        1030 cycle 2 rc=1 fail=1
        1030 SUSPEND_SUCCESS end=4
        1030 FAILED SUSPENDFAIL cycle=2 rc=1 fail=1
        """)
        let result = await items(board).runT07(targetCycles: 2)
        XCTAssertTrue(result.condemnsMaterial)
        XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 2)
    }

    func testPanicSurvivesLogLossAndStillRequiresCleanup() async {
        let board = ScriptedBench.board()
        let path = "/userdata/az0x-ddr/t08_reboot/progress.log"
        finishOnce(board, path: path, log: "1000 INSTALLED\n1020 FAILED PANIC")
        let result = await items(board).runT08(targetBoots: 1)
        XCTAssertTrue(result.condemnsMaterial)
        XCTAssertTrue(result.criteria.contains { $0.name == "pstore panic" && !$0.passed })
        XCTAssertTrue(result.validity.contains { $0.name == "已移除自启重启服务" && $0.passed })
        XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 2)
    }

    func testSuspendCannotPassWithoutTheFinalBootID() async {
        let board = ScriptedBench.board()
        let path = "/userdata/az0x-ddr/t07_suspend/progress.log"
        board.advance = { b, _ in
            if b.log.last?.contains(path) == true {
                b.files.removeValue(forKey: "/proc/sys/kernel/random/boot_id")
            }
        }
        let result = await items(board).runT07()
        XCTAssertNil(result.verdict)
        XCTAssertTrue(result.detail?.contains("boot_id") == true)
        XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 1)
    }

    func testEmmcCountsFailuresFromTheSameLogWithoutGrep() async {
        for (reason, check) in [("COPYFAIL", "拷贝失败"), ("VERIFYFAIL", "md5 校验失败")] {
            let board = ScriptedEmmc.board()
            let path = "\(ScriptedEmmc.burnin)/progress.log"
            finishOnce(board, path: path, log: """
            1000 PLAN target=1 dirs=5 settle=1
            1001 LOOP 1 written=125MB
            1002 FAILED \(reason) loop=2 dir=2
            """)
            let result = await EmmcItems(adb: board, clock: SimClock()).runE05(targetN: 1)
            XCTAssertTrue(result.condemnsMaterial)
            XCTAssertEqual(result.criteria.first { $0.name == check }?.actual, "1")
            XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 2)
        }
    }

    func testAbortRetainsTheReasonAndEvidence() async {
        let board = ScriptedEmmc.board()
        let path = "\(ScriptedEmmc.burnin)/progress.log"
        let log = "1000 START\n1001 ABORTED DEVSIZEFAIL"
        finishOnce(board, path: path, log: log)
        let result = await EmmcItems(adb: board, clock: SimClock()).runE05()
        guard case .interrupted = result.execution else { return XCTFail("Expected interruption") }
        XCTAssertTrue(result.detail?.contains("DEVSIZEFAIL") == true)
        XCTAssertEqual(result.evidence.first?.body, log)
        XCTAssertEqual(board.log.filter { $0.contains(path) }.count, 2)
    }

    func testEmmcAlreadyFinishedAtStartupDoesNotNeedAnotherConnection() async {
        let board = ScriptedEmmc.board(burninLog: """
        1000 PLAN target=15028MB
        1001 LOOP 1 written=15028MB
        1002 ALLDONE loops=1 written=15028MB target=15028MB
        """)
        board.online = { false }
        board.advance = { b, _ in
            if b.log.last?.contains("/progress.log") == true {
                b.shellFailures = [("", ScriptedBoardSession.timedOut())]
            }
        }
        let result = await EmmcItems(adb: board, clock: SimClock()).runE05(targetN: 1)
        XCTAssertEqual(result.verdict, .passed)
        XCTAssertEqual(board.log.filter { $0.contains("/progress.log") }.count, 1)
    }

    func testTruncatedTerminalIsRejectedEvenWithoutAnObserver() async {
        let board = ScriptedBoardSession()
        let partial = ShellResult(exitCode: 0, stdout: "1000 ALLDONE", stderr: "", duration: 0,
                                  timedOut: false, cancelled: false, outputTruncated: true)
        board.shellFailures = [("progress.log", partial)]
        let bt = BoardTest(adb: board, directory: ScriptedEmmc.burnin, payload: "", clock: SimClock())
        let read = await bt.readOutcome("progress.log")
        XCTAssertFalse(read.ok)
        XCTAssertTrue(read.text.isEmpty)
    }
}
