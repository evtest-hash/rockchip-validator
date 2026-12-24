import XCTest
@testable import ValidationCore

/// Flashing reports both of its halves.
///
/// The tool exiting 0 is not the end of T04: the board it wrote has to come back on adb, and whether
/// it does is a criterion of this item. That wait ran for up to three minutes emitting nothing, so
/// the screen sat at 刷入镜像 100% and read as though the software had stopped — which is what it
/// was reported as.
final class FlashWaitReportedTests: XCTestCase {

    private func tool() -> ScriptedMaskromTool {
        ScriptedMaskromTool([
            "--detect": .init(json: ["detect": ["pass": true, "type": "LPDDR4X",
                                                "capacityMB": 4096, "channels": 2, "csPerDie": 2,
                                                "cfg": "az08.cfg"],
                                     "cpuid": "c0ffee01", "serial": "34376b2c031e323e"],
                              exitCode: 0),
        ])
    }

    private func flash(_ flow: ValidationFlow, board: ScriptedBoardSession,
                       flasher: ScriptedFlasher = ScriptedFlasher(), clock: SimClock = SimClock()) async -> Run {
        let items = flow == .ddr ? TestItem.ddrItems.filter { ["T04", "T05"].contains($0.code) }
                                 : Array(TestItem.emmcItems.prefix(2))
        let plan = RunPlan(batchID: "AZ08", model: .az08, flow: flow, items: items,
                           burninPhases: [], deviceID: "002-1.4-2207-350e-NA", image: readyImage)
        let validator = Validator(plan: plan, tool: tool(), boardSession: { _ in board },
                                  flashTool: flasher, clock: clock)
        return await validator.run { _ in }
    }

    func testInterruptedFlashStopsBeforeADBRegardlessOfExitCode() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            let code = flow == .ddr ? "T04" : "E01"
            for (timeout, exit) in [(true, Int32(0)), (true, 9), (false, 0)] {
                let board = ScriptedBoardSession()
                let flasher = ScriptedFlasher()
                flasher.timedOut = timeout
                flasher.cancelled = !timeout
                flasher.exitCode = exit
                let run = await flash(flow, board: board, flasher: flasher)
                let r = try XCTUnwrap(run.results[code])
                XCTAssertNil(r.verdict)
                XCTAssertTrue(r.detail?.contains(timeout ? "超时" : "取消") == true)
                XCTAssertFalse(r.evidence.isEmpty)
                XCTAssertEqual(board.onlineChecks, 0)
                XCTAssertEqual(run.stoppedAt, code)
            }
        }
    }

    func testFlashReturningLateWithoutTimeoutFlagStopsBeforeADB() async {
        let clock = SimClock()
        let board = ScriptedBoardSession()
        let flasher = ScriptedFlasher()
        flasher.onFlash = { timeout in
            XCTAssertEqual(timeout, 1800)
            clock.advance(by: timeout + 5)
        }
        let run = await flash(.ddr, board: board, flasher: flasher, clock: clock)
        XCTAssertEqual(run.stoppedAt, "T04")
        XCTAssertTrue(run.results["T04"]?.detail?.contains("超时") == true)
        XCTAssertEqual(board.onlineChecks, 0)
    }

    func testBootDeadlineIncludesTimeSpentListingDevices() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            let code = flow == .ddr ? "T04" : "E01"
            for delay in [2.0, 2.01, 3.0, 27.0] {
                let clock = SimClock()
                let board = flow == .ddr ? ScriptedBench.board() : ScriptedEmmc.board()
                var start: TimeInterval?
                board.online = {
                    guard let start else {
                        start = clock.now
                        return false
                    }
                    let elapsed = clock.now - start
                    if elapsed < 178 { return false }
                    if elapsed == 178 { clock.advance(by: delay) }
                    return true
                }
                let run = await flash(flow, board: board, clock: clock)
                let r = try XCTUnwrap(run.results[code])
                let time = r.measurements.first { $0.name == "首次启动耗时" }
                XCTAssertEqual(board.onlineTimeouts.first, 30)
                XCTAssertEqual(board.onlineTimeouts.min(), 2)
                if delay == 2 {
                    XCTAssertEqual(r.verdict, .passed)
                    XCTAssertEqual(time?.value.display, "180 s")
                    XCTAssertNotNil(run.results[flow == .ddr ? "T05" : "E02"])
                } else {
                    XCTAssertNil(time)
                    XCTAssertNil(r.verdict)
                    XCTAssertEqual(run.stoppedAt, code)
                    XCTAssertNil(run.results[flow == .ddr ? "T05" : "E02"])
                }
            }
        }
    }

    func testBootDeadlineKeepsTheLastProbeWithoutStartingAnother() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            let code = flow == .ddr ? "T04" : "E01"
            for lastStatus: Bool? in [false, nil] {
                let clock = SimClock()
                let board = ScriptedBoardSession()
                let flasher = ScriptedFlasher()
                var start: TimeInterval = 0
                flasher.onFlash = { _ in start = clock.now }
                board.online = { clock.now - start < 178 ? false : lastStatus }

                let run = await flash(flow, board: board, flasher: flasher, clock: clock)
                let r = try XCTUnwrap(run.results[code])
                XCTAssertEqual(clock.now - start, 180)
                XCTAssertEqual(board.onlineChecks, 90)
                XCTAssertEqual(board.onlineTimeouts.last, 2)
                XCTAssertEqual(r.criteria.first { $0.name == "刷机后设备上线" }?.passed, lastStatus)
                XCTAssertEqual(run.stoppedAt, code)
            }
        }
    }

    func testADBFailureCanRecoverButCannotCondemnTheBoard() async throws {
        let board = ScriptedBench.board()
        var attempts = 0
        board.online = {
            attempts += 1
            return attempts == 1 ? nil : true
        }
        let recovered = await flash(.ddr, board: board)
        XCTAssertEqual(recovered.results["T04"]?.verdict, .passed)
        XCTAssertNotNil(recovered.results["T05"])

        board.online = { nil }
        let lost = await flash(.emmc, board: board)
        let r = try XCTUnwrap(lost.results["E01"])
        XCTAssertNil(r.verdict)
        XCTAssertTrue(r.detail?.contains("ADB") == true)
        XCTAssertEqual(lost.stoppedAt, "E01")
        XCTAssertNil(lost.results["E02"])
    }

    func testCancellationDuringBootProbeDoesNotFailOrPassTheBoard() async throws {
        let board = ScriptedBoardSession()
        board.online = {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let run = await Task { await self.flash(.ddr, board: board) }.value
        let r = try XCTUnwrap(run.results["T04"])
        XCTAssertNil(r.verdict)
        XCTAssertTrue(r.detail?.contains("取消") == true)
        XCTAssertEqual(run.stoppedAt, "T04")
        XCTAssertNil(run.results["T05"])
    }

    func testFailedADBListingCannotConfirmBootFromPartialOutput() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        #!/bin/sh
        printf 'List of devices attached\\n34376b2c031e323e\\tdevice\\n'
        exit 1
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let serials = await Adb.onlineSerials(executable: file.path)
        XCTAssertTrue(serials.isEmpty)
    }

    /// The board never comes back, so the wait runs to its limit — the longest this can be, and the
    /// case that has to be legible while it happens.
    func testTheWaitAfterWritingIsReportedInSecondsAgainstItsLimit() async {
        let board = ScriptedBench.board()
        board.online = { false }                 // flashed, never boots
        var p = RunPlan(batchID: "AZ08-DDR", model: .az08, flow: .ddr,
                        items: TestItem.ddrItems.filter { $0.code == "T04" },
                        burninPhases: Set(BurninPhase.allCases),
                        deviceID: "002-1.4-2207-350e-NA")
        p.image = readyImage
        let v = Validator(plan: p, tool: tool(), boardSession: { _ in board },
                          flashTool: ScriptedFlasher(), clock: SimClock())

        var steps: [StepProgress] = []
        let run = await v.run { if case let .step(s) = $0 { steps.append(s) } }

        let waits = steps.filter { $0.label == "等待板子启动" }
        XCTAssertFalse(waits.isEmpty, "写完之后那段等待必须报出来：\(steps.map(\.label))")
        XCTAssertEqual(waits.first?.metric, .seconds, "秒，不是百分比")
        XCTAssertEqual(waits.first?.total, Int64(Thresholds.bootBackSeconds),
                       "上限要写出来 —— 它就是判据本身")
        XCTAssertTrue(waits.map(\.done) == waits.map(\.done).sorted(), "已等的秒数只增不减")
        XCTAssertEqual(waits.last?.done, Int64(Thresholds.bootBackSeconds))
        XCTAssertEqual(waits.first?.valueText.contains("上限"), true, waits.first?.valueText ?? "")

        // And the item still concludes the way it did: a board that never came back failed T04.
        XCTAssertEqual(run.results["T04"]?.criteria.first { $0.name == "刷机后设备上线" }?.passed,
                       false)
    }

    /// A board that answers at once produces the verdict without a wait to report.
    func testABoardThatIsAlreadyThereReportsNoWait() async {
        var p = RunPlan(batchID: "AZ08-DDR", model: .az08, flow: .ddr,
                        items: TestItem.ddrItems.filter { $0.code == "T04" },
                        burninPhases: Set(BurninPhase.allCases),
                        deviceID: "002-1.4-2207-350e-NA")
        p.image = readyImage
        let v = Validator(plan: p, tool: tool(), boardSession: { _ in ScriptedBench.board() },
                          flashTool: ScriptedFlasher(), clock: SimClock())

        var steps: [StepProgress] = []
        let run = await v.run { if case let .step(s) = $0 { steps.append(s) } }

        XCTAssertTrue(steps.filter { $0.label == "等待板子启动" }.isEmpty,
                      "没等就不该报等待：\(steps.map(\.label))")
        XCTAssertEqual(run.results["T04"]?.verdict, .passed,
                       String(describing: run.results["T04"]?.detail))
    }

    /// Seconds read as seconds. A percentage of an allowance is not a reading of anything.
    func testSecondsAreWordedAsSeconds() {
        let waiting = StepProgress(metric: .seconds, code: "T04", label: "等待板子启动",
                                   done: 42, total: 180)
        XCTAssertEqual(waiting.valueText, "已等 42 秒 / 上限 180 秒")
        XCTAssertEqual(StepProgress(metric: .seconds, code: "T04", label: "等待板子启动",
                                    done: 42, total: nil).valueText, "已等 42 秒")
    }
}
