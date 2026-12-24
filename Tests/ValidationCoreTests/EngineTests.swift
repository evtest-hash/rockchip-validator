import XCTest
@testable import ValidationCore

/// The engine, driving the whole sequence against a declared board.
///
/// The behaviour worth testing here is not any one item — it is what the sequence does *between*
/// items. That decision was a property of the outcome enum in the first iteration, so it could not
/// be varied or tested; here it is `Flow.after`, and these are the cases that matter.
final class EngineTests: XCTestCase {

    private func plan(items: [TestItem] = TestItem.ddrItems,
                      flow: ValidationFlow = .ddr) -> RunPlan {
        var p = RunPlan(batchID: "AZ08-DDR-20260824", runID: "run-1", model: .az08, flow: flow,
                        items: items, burninPhases: Set(BurninPhase.allCases),
                        deviceID: "002-1.4-2207-350e-NA")
        p.burninSeconds = 43_200
        p.cycles = 3_000
        p.image = readyImage
        return p
    }

    private func tool() -> ScriptedMaskromTool {
        ScriptedMaskromTool([
            "--detect": .init(json: ["detect": ["pass": true, "type": "LPDDR4X", "capacityMB": 8192,
                                                "channels": 4, "csPerDie": 1,
                                                "tier": "uniqueByCoarse", "cfg": "lpddr4x.cfg"],
                                    "cpuid": "c0ffee01", "serial": "34376b2c031e323e"],
                              exitCode: 0),
            "--solder": .init(json: ["solder": ["pass": true, "bootSucceeded": true,
                                                "log": "Size=8192MB BW=64"]],
                              exitCode: 0),
            "--eyescan": .init(json: ["eyescan": ["pass": true, "completed": true, "wedged": false,
                                      "bytes": 40_960, "transcript": "all result: pass"],
                                      "elapsedMs": 800_000], exitCode: 0),
        ])
    }

    /// Runs the plan and returns the record plus every event, in order.
    private func execute(_ p: RunPlan, tool: ScriptedMaskromTool,
                         board: ScriptedBoardSession) async -> (Run, [RunEvent]) {
        var events: [RunEvent] = []
        let v = Validator(plan: p, tool: tool, boardSession: { _ in board },
                          flashTool: ScriptedFlasher(), clock: SimClock())
        let run = await v.run { events.append($0) }
        return (run, events)
    }

    // MARK: - What the sequence does between items

    /// The regression this whole iteration exists to prevent, at the level that decides it.
    ///
    /// T05 is record-only and has seven ways to fail on our side. Here the firmware has no
    /// `stress-ng`, and the engine must carry straight on into the long items.
    func testTheEngineCarriesOnPastARecordOnlyItemThatCouldNotBeMeasured() async {
        let board = ScriptedBench.board(t05Missing: true)
        let (run, events) = await execute(plan(items: Array(TestItem.ddrItems.prefix(6))),
                                         tool: tool(), board: board)

        XCTAssertNil(run.stoppedAt, "T05 测不成不该终止整轮：\(String(describing: run.stoppedAt))")
        XCTAssertFalse(run.results["T05"]?.condemnsMaterial ?? true)
        XCTAssertEqual(run.results["T06"]?.verdict, .passed, "拷机必须照样跑完")
        XCTAssertTrue(events.contains { if case .itemStarted(let i) = $0 { return i.code == "T06" }
                                        else { return false } },
                      "T06 必须真的被启动过")
    }

    /// A defect stops the run, and the items after it are absent rather than guessed at.
    func testTheEngineStopsAtADefect() async {
        let (run, _) = await execute(plan(), tool: tool(),
                                     board: ScriptedBench.board(t06Defect: true))

        XCTAssertEqual(run.stoppedAt, "T06")
        XCTAssertTrue(run.results["T06"]?.condemnsMaterial == true)
        XCTAssertNil(run.results["T07"], "终止之后的项目不该有结果")
        XCTAssertEqual(run.notRunItems.map(\.code), ["T07", "T08"])
    }

    func testFirstSuspendFailureStopsBeforeReboot() async throws {
        for reason in ["rc=1 fail=0", "rc=0 fail=1"] {
            let board = ScriptedBench.board()
            board.files["/userdata/az0x-ddr/t07_suspend/progress.log"] = """
            1000 SUSPEND_SUCCESS start=3
            1015 cycle 1 \(reason)
            1015 SUSPEND_SUCCESS end=3
            1015 FAILED SUSPENDFAIL cycle=1 \(reason)
            """
            var p = plan(items: Array(TestItem.ddrItems.suffix(2)))
            p.boardSerial = board.serial
            let (run, _) = await execute(p, tool: tool(), board: board)
            let r = try XCTUnwrap(run.results["T07"])
            XCTAssertTrue(r.condemnsMaterial)
            XCTAssertTrue(r.detail?.contains("挂起失败") == true, r.detail ?? "")
            XCTAssertEqual(run.stoppedAt, "T07")
            XCTAssertEqual(run.notRunItems.map(\.code), ["T08"])
        }
    }

    func testFirstBurnInFailureStopsBeforeE06() async throws {
        for (reason, check) in [("COPYFAIL", "拷贝失败"), ("VERIFYFAIL", "md5 校验失败")] {
            let board = ScriptedEmmc.board(burninLog: """
            1000 PLAN target=20 dirs=5 settle=1
            1001 FAILED \(reason) loop=1 dir=0
            """)
            // The terminal line is sufficient even if a subsequent grep fails.
            board.shellFailures = [("grep -c '\(reason)'", ScriptedBoardSession.timedOut())]
            var p = plan(items: Array(TestItem.emmcItems.suffix(2)), flow: .emmc)
            p.boardSerial = board.serial
            let (run, _) = await execute(p, tool: tool(), board: board)
            let r = try XCTUnwrap(run.results["E05"])
            XCTAssertTrue(r.condemnsMaterial)
            XCTAssertTrue(r.detail?.contains(check) == true, r.detail ?? "")
            XCTAssertEqual(r.measurements.first { $0.name == "完成轮次" }?.value.display, "0")
            XCTAssertEqual(r.measurements.first { $0.name == "实际写入" }?.value.display, "0 MiB")
            XCTAssertEqual(run.stoppedAt, "E05")
            XCTAssertEqual(run.notRunItems.map(\.code), ["E06"])
        }
    }

    func testZeroSuccessStillNeedsAnExplicitFirstFailure() async {
        for terminal in ["ALLDONE 1", "FAILED SUSPENDFAIL cycle=1 rc=1",
                         "FAILED SUSPENDFAIL cycle=1 rc=0 fail=0"] {
            let board = ScriptedBench.board()
            board.files["/userdata/az0x-ddr/t07_suspend/progress.log"] = """
            1000 SUSPEND_SUCCESS start=3
            1015 cycle 1 rc=0 fail=0
            1015 SUSPEND_SUCCESS end=3
            1015 \(terminal)
            """
            let items = BoardItems(adb: board, soc: .rk3576, channels: 4, busBitsPerChannel: 16,
                                   clock: SimClock())
            let r = await items.runT07(targetCycles: 1)
            XCTAssertNil(r.verdict, terminal)
        }
        for terminal in ["ALLDONE loops=0 written=0MB", "FAILED COPYFAIL loop=1", "ABORTED VERIFYFAIL"] {
            let board = ScriptedEmmc.board(burninLog: "1000 PLAN target=20\n1001 \(terminal)")
            let r = await EmmcItems(adb: board, clock: SimClock()).runE05()
            XCTAssertNil(r.verdict, terminal)
        }
    }

    /// A healthy board runs the whole sequence.
    func testAHealthyBoardRunsEveryItem() async {
        let (run, events) = await execute(plan(), tool: tool(), board: ScriptedBench.board())

        XCTAssertNil(run.stoppedAt)
        XCTAssertTrue(run.notRunItems.isEmpty, "\(run.notRunItems.map(\.code))")
        XCTAssertEqual(run.notPassedItems.count, 0)
        XCTAssertEqual(run.noResultItems.count, 0)
        let finished = events.filter { if case .finished = $0 { return true } else { return false } }
        XCTAssertEqual(finished.count, 1, "finished 必须恰好发一次")
    }

    // MARK: - The callback is ordered by construction

    /// One run, one producer, one consumer, called synchronously — so a caller never has to keep
    /// order itself, and cannot get it wrong.
    ///
    /// This was not free before. Fanning out several boards inside the core meant funnelling their
    /// events together, and the first attempt did that with a task per event: tasks have no ordering
    /// guarantee, so `▶ T03` printed before `T02 未得结果` on the first two-board run, and applying
    /// them to observable state let a finished item overwrite the one that had just started. Running
    /// one board here removes the funnel, and with it that whole class of mistake.
    func testEventsArriveInTheOrderTheyHappened() async {
        var seen: [String] = []
        let v = Validator(plan: plan(), tool: tool(),
                          boardSession: { _ in ScriptedBench.board() },
                          flashTool: ScriptedFlasher(), clock: SimClock())
        _ = await v.run { event in
            switch event {
            case let .itemStarted(item):        seen.append("▶\(item.code)")
            case let .itemFinished(item, _):    seen.append("■\(item.code)")
            default: break
            }
        }

        // Every item's own finish follows its own start, with nothing between them.
        for (i, mark) in seen.enumerated() where mark.hasPrefix("■") {
            XCTAssertEqual(seen[i - 1], "▶" + mark.dropFirst(),
                           "顺序错了：\(seen)")
        }
        XCTAssertFalse(seen.isEmpty)
    }

    // MARK: - Fetching is a step before the run

    /// A run handed no image does not go and get one, and does not write anything.
    ///
    /// Fetching used to live inside the flashing item, so every board asked CI independently and
    /// downloaded independently — which is the only reason "several boards need one download" ever
    /// looked like a concurrency problem. It is one step that happens before the boards do.
    func testARunWithNoImageFlashesNothingAndBlamesNoBoard() async {
        var p = plan()
        p.image = nil
        let flasher = ScriptedFlasher()
        let v = Validator(plan: p, tool: tool(), boardSession: { _ in ScriptedBench.board() },
                          flashTool: flasher, clock: SimClock())
        let run = await v.run { _ in }

        let t04 = run.results["T04"]
        XCTAssertFalse(t04?.condemnsMaterial ?? true, "没有镜像是我们这边的事，说明不了物料任何问题")
        XCTAssertNil(t04?.verdict)
        XCTAssertTrue(t04?.detail?.contains("没有可刷的镜像") == true, t04?.detail ?? "")
        XCTAssertTrue(flasher.flashed.isEmpty, "一个字节都不该往板子上写：\(flasher.flashed)")
        XCTAssertEqual(run.stoppedAt, "T04", "刷不了就停在这儿，别再往下跑板载项")
    }

    /// And the image it is handed is the one that reaches the board — recorded, so a report says
    /// which build this board carries.
    func testTheImageAReceivesIsTheOneRecorded() async {
        let (run, _) = await execute(plan(), tool: tool(), board: ScriptedBench.board())
        let t04 = run.results["T04"]

        XCTAssertEqual(t04?.measurements.first { $0.name == "镜像" }?.value.display,
                       "image-raw-format-AZ08.img")
        XCTAssertEqual(t04?.measurements.first { $0.name == "镜像校验" }?.value.display,
                       "sha256 与 CI 记录一致")
    }

    // MARK: - A board that is not there

    /// The wait for a board used to have no limit, on the reasoning that pressing maskrom is a
    /// manual step with the operator standing there. A batch does not work that way: a board is
    /// named because it was already listed, and claimed before its bench began.
    ///
    /// Found on a two-board run where one board dropped off the bus: the other finished, wrote its
    /// report and released its socket, and `rkval run` still did not return.
    func testABoardThatIsNotOnTheBusEndsItsBenchInsteadOfWaitingForEver() async {
        var p = plan()
        p = RunPlan(batchID: p.batchID, runID: p.runID, model: p.model, flow: p.flow,
                    items: p.items, burninPhases: p.burninPhases,
                    deviceID: "002-9.9-2207-350e-NA")      // never enumerated
        let (run, _) = await execute(p, tool: tool(), board: ScriptedBench.board())

        XCTAssertNotNil(run.finishedAt, "整轮必须结束，不能永远等下去")
        let first = run.results[TestItem.ddrItems.first!.code]
        XCTAssertFalse(first?.condemnsMaterial ?? true, "板子不在，说明不了物料任何事")
        XCTAssertTrue(first?.detail?.contains("不在 maskrom") == true,
                      String(describing: first?.detail))
    }

    // MARK: - Flashing is done when the board comes back, not when the tool exits 0

    func testFlashRejectsAnAbsentTargetOrWrongPIDEvenWithAnotherBoardPresent() async {
        let flasher = ScriptedFlasher()
        let bus = tool()
        let target = plan().deviceID
        let item = MaskromItems(cli: bus, soc: .rk3576, deviceID: target)
        bus.enumerated = [.init(id: "002-1.5-2207-350e-NA", pid: "0x350e")]
        let missing = await item.runFlash(code: "T04", image: readyImage, flashTool: flasher)
        XCTAssertNil(missing.verdict)
        XCTAssertTrue(missing.detail?.contains("目标设备在位") == true)

        bus.enumerated.append(.init(id: "002-1.6-2207-350a-NA", pid: "0x350a"))
        let wrong = MaskromItems(cli: bus, soc: .rk3576, deviceID: "002-1.6-2207-350a-NA")
        let mismatch = await wrong.runFlash(code: "T04", image: readyImage, flashTool: flasher)
        XCTAssertNil(mismatch.verdict)
        XCTAssertTrue(mismatch.detail?.contains("型号相符") == true)
        XCTAssertTrue(flasher.flashed.isEmpty)
    }

    func testFlashFailureStopsBeforeADB() async {
        let flasher = ScriptedFlasher()
        flasher.exitCode = 6
        let p = plan(items: TestItem.emmcItems, flow: .emmc)
        let validator = Validator(plan: p, tool: tool(), boardSession: { _ in
            XCTFail("刷机失败后不应连接 ADB")
            return nil
        }, flashTool: flasher, clock: SimClock())

        let run = await validator.run { _ in }
        XCTAssertEqual(flasher.flashed, [p.deviceID])
        XCTAssertEqual(run.stoppedAt, "E01")
        XCTAssertEqual(run.results["E01"]?.criteria.first?.actual, "6")
        XCTAssertNil(run.results["E02"])
    }

    func testConcurrentBoardsOfOneModelKeepTheirSocketsAndOTPSerials() async {
        let first = "002-1.4-2207-350e-NA", second = "002-1.5-2207-350e-NA"
        let bus = ScriptedMaskromTool()
        bus.enumerated = [first, second].map { .init(id: $0, pid: "0x350e") }
        bus.detectByDevice = [
            first: .init(json: ["cpuid": "c0ffee01", "serial": "34376b2c031e323e"]),
            second: .init(json: ["cpuid": "c0ffee02", "serial": "7413b4e0bbc37640"]),
        ]
        let image = readyImage
        @Sendable func check(_ id: String, serial: String) async {
            let p = RunPlan(batchID: "AZ08-DDR", model: .az08, flow: .ddr,
                            items: TestItem.ddrItems.filter { $0.code == "T04" },
                            burninPhases: [], deviceID: id, image: image)
            let flasher = ScriptedFlasher()
            let validator = Validator(plan: p, tool: bus, boardSession: { bound in
                XCTAssertEqual(bound, serial)
                return ScriptedBoardSession(serial: bound)
            }, flashTool: flasher, clock: SimClock())
            let run = await validator.run { _ in }
            XCTAssertEqual(flasher.flashed, [id])
            XCTAssertEqual(run.board.socket, id)
            XCTAssertEqual(run.board.serial, serial)
            XCTAssertEqual(run.results["T04"]?.verdict, .passed)
        }
        async let a: Void = check(first, serial: "34376b2c031e323e")
        async let b: Void = check(second, serial: "7413b4e0bbc37640")
        _ = await (a, b)
    }

    /// A board that takes the image and never boots. The write path this item tests is the whole
    /// path, so this is a defect in the material — and it must be named on T04, which has criteria,
    /// rather than on the first board item, which is record-only and can only say 未得结果.
    func testAFlashedBoardThatNeverComesUpFailsT04AndStopsTheRun() async {
        let board = ScriptedBench.board()
        board.online = { false }
        let (run, _) = await execute(plan(), tool: tool(), board: board)

        let t04 = run.results["T04"]
        XCTAssertTrue(t04?.condemnsMaterial == true,
                      "\(String(describing: t04?.execution))｜\(String(describing: t04?.detail))")
        XCTAssertTrue(t04?.criteria.contains { $0.name == "刷机后设备上线" && !$0.passed } == true,
                      "\(t04?.criteria.map(\.name) ?? [])")
        XCTAssertEqual(run.stoppedAt, "T04", "刷机项不通过必须停在这儿，别再往下跑板载项")
        XCTAssertNil(run.results["T05"], "T05 不该被执行，更不该由它来背这个锅")
    }

    /// And when it does come up, the flash records how long that took.
    func testABoardThatComesUpRecordsItsFirstBootTime() async {
        let (run, _) = await execute(plan(), tool: tool(), board: ScriptedBench.board())

        let t04 = run.results["T04"]
        XCTAssertEqual(t04?.verdict, .passed, String(describing: t04?.detail))
        XCTAssertTrue(t04?.criteria.contains { $0.name == "刷机后设备上线" && $0.passed } == true)
        XCTAssertTrue(t04?.measurements.contains { $0.name == "首次启动耗时" } == true,
                      "\(t04?.measurements.map(\.name) ?? [])")
    }

    // MARK: - Sequences that cannot work are refused before a board is touched

    func testABoardSequenceWithoutFlashingIsRefused() async {
        let items = TestItem.ddrItems.filter { $0.code != "T04" }
        let (run, events) = await execute(plan(items: items), tool: tool(),
                                         board: ScriptedBench.board())

        XCTAssertEqual(run.stoppedAt, items.first?.code)
        XCTAssertTrue(run.results[items.first!.code]?.detail?.contains("序列不自洽") == true)
        XCTAssertFalse(events.contains { if case .waitingForBoard = $0 { return true }
                                         else { return false } },
                       "拒绝要发生在碰板子之前")
    }

    /// The other way to satisfy "the board must carry our test firmware": say which board already
    /// does. Without this, re-running only the board items costs a maskrom entry and a flash each
    /// time, which is minutes of a person's attention per attempt.
    func testABoardOnlySequenceBindsToTheNamedBoardAndNeverWaitsForMaskrom() async {
        var p = plan(items: TestItem.ddrItems.filter { $0.domain == .board })
        p.boardSerial = "7413b4e0bbc37640"
        var askedFor: String?
        var events: [RunEvent] = []
        let v = Validator(plan: p, tool: tool(),
                          boardSession: { askedFor = $0; return ScriptedBench.board() },
                          flashTool: ScriptedFlasher(), clock: SimClock())
        let run = await v.run { events.append($0) }

        XCTAssertEqual(askedFor, "7413b4e0bbc37640", "必须去连指定的那块板")
        XCTAssertNil(run.stoppedAt, String(describing: run.results.values.first?.detail))
        XCTAssertEqual(run.results["T06"]?.verdict, .passed)
        XCTAssertEqual(run.results["T08"]?.verdict, .passed)
        XCTAssertFalse(events.contains { if case .waitingForBoard = $0 { return true }
                                         else { return false } },
                       "序列里没有 maskrom 项，就不该去等 maskrom")
        let md = ReportRenderer.render(run)
        XCTAssertTrue(md.contains("本次范围"), "跑了哪些项、每项多少量，报告必须写：\n\(md)")
        XCTAssertTrue(md.contains("未选"), "没跑的项要点名：\n\(md)")
    }

    func testAnEmmcPlanRunsItsOwnItems() async {
        var p = RunPlan(batchID: "AZ08-EMMC-20260825", model: .az08, flow: .emmc,
                        items: TestItem.emmcItems, burninPhases: Set(BurninPhase.allCases),
                        deviceID: "002-1.4-2207-350e-NA")
        p.emmcTargetN = 20
        p.image = readyImage
        let board = ScriptedEmmc.board()
        let v = Validator(plan: p, tool: tool(), boardSession: { _ in board },
                          flashTool: ScriptedFlasher(), clock: SimClock())
        let run = await v.run { _ in }

        XCTAssertNil(run.stoppedAt, String(describing: run.results.values.first?.detail))
        for code in ["E01", "E02", "E04", "E05"] {
            XCTAssertEqual(run.results[code]?.verdict, .passed,
                           "\(code)：\(String(describing: run.results[code]?.detail))")
        }
        // Measured, never judged — the same shape T01 and T05 have in the DDR flow.
        XCTAssertEqual(run.results["E03"]?.verdict, .noCriterion)
        XCTAssertEqual(run.results["E06"]?.verdict, .noCriterion)
        XCTAssertTrue(board.unmatched.isEmpty, "场景没覆盖：\(board.unmatched)")
    }

    // MARK: - The record it produces

    func testTheRunCarriesTheBoardItActuallyTalkedTo() async {
        let (run, _) = await execute(plan(), tool: tool(), board: ScriptedBench.board())

        XCTAssertEqual(run.board.serial, "34376b2c031e323e")
        XCTAssertEqual(run.board.cpuid, "c0ffee01")
        XCTAssertEqual(run.board.socket, "002-1.4-2207-350e-NA")
        XCTAssertNotNil(run.finishedAt)
    }
}
