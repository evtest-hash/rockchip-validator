import XCTest
@testable import ValidationCore
import ValidationSession

final class BurnInDisconnectTests: XCTestCase {
    private let base = "/userdata/az0x-ddr/t06_burnin"
    private let bootID = "/proc/sys/kernel/random/boot_id"
    private let active = "1000 OOM start=0\n1001 PHASES ABC\n1002 PHASE_A_START freq=2112000000"

    /// The script runs on the board, independently of the host polling it.
    private func runningBoard() -> ScriptedBoardSession {
        let board = ScriptedBench.board()
        board.files["\(base)/progress.log"] = active
        board.files["\(base)/pid"] = "42"
        board.answers.append(("[ -d /proc/42 ]", "yes"))
        return board
    }

    private func burnIn(_ board: ScriptedBoardSession, _ clock: SimClock,
                        onProgress: ((LongTestProgress) -> Void)? = nil) async -> ItemResult {
        await BoardItems(adb: board, soc: .rk3576, channels: 4, busBitsPerChannel: 16,
                         clock: clock).runT06(onProgress: onProgress)
    }

    @MainActor
    func testContinuousLossStopsAtT06WithoutReadingLogsFromTheLostBoard() async throws {
        let board = runningBoard()
        let clock = SimClock()
        var commandCount = 0
        board.online = { [weak board] in
            if clock.now < 10 { return true }
            if commandCount == 0 { commandCount = board?.log.count ?? 0 }
            return false
        }
        let plan = RunPlan(batchID: "disconnect", model: .az08, flow: .ddr,
                           items: Array(TestItem.ddrItems.suffix(3)),
                           burninPhases: Set(BurninPhase.allCases), deviceID: "",
                           boardSerial: board.serial)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let validator = Validator(plan: plan, tool: ScriptedMaskromTool([:]),
                                  boardSession: { _ in board }, flashTool: nil, clock: clock, archiveFolder: folder)
        var events: [RunEvent] = []
        let run = await validator.run { events.append($0) }
        let bench = Bench(deviceID: plan.deviceID, plan: plan)
        var offline: [Double] = []
        for event in events {
            bench.apply(event)
            if case .longTest("T06", _) = event, let away = bench.longProgress(of: "T06")?.awayFor {
                offline.append(away)
            }
        }
        XCTAssertEqual(bench.ending, .failed("T06"))
        XCTAssertNil(bench.longProgress(of: "T06"))
        let r = try XCTUnwrap(run.results["T06"])
        XCTAssertEqual(clock.now, 320) // first offline at 10, still tolerated at 310, fails at 320
        XCTAssertEqual(offline, Array(stride(from: 0.0, through: 310, by: 10)))
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertTrue(r.detail?.contains("失联") == true)
        XCTAssertTrue(r.evidence.contains { $0.body.contains("PHASE_A_START") })
        XCTAssertEqual(board.log.count, commandCount)
        XCTAssertEqual(board.onlineChecks, 34) // one bind, then probes at 0, 10, ..., 320
        XCTAssertEqual(run.stoppedAt, "T06")
        XCTAssertEqual(run.notRunItems.map(\.code), ["T07", "T08"])
        XCTAssertTrue(ReportRenderer.render(run).contains("失联"))
    }

    func testUnconfirmedBurnInCannotOverlapWithSuspend() async {
        let board = runningBoard()
        board.shellFailures = [("\(base)/progress.log", ScriptedBoardSession.timedOut())]
        let plan = RunPlan(batchID: "startup", model: .az08, flow: .ddr,
                           items: Array(TestItem.ddrItems.suffix(3)),
                           burninPhases: Set(BurninPhase.allCases), deviceID: "",
                           boardSerial: board.serial)
        let validator = Validator(plan: plan, tool: ScriptedMaskromTool([:]),
                                  boardSession: { _ in board }, flashTool: nil, clock: SimClock())
        let run = await validator.run { _ in }
        XCTAssertEqual(run.results["T06"]?.execution, .unconfirmedStart)
        XCTAssertEqual(run.stoppedAt, "T06")
        XCTAssertEqual(run.notRunItems.map(\.code), ["T07", "T08"])
        XCTAssertEqual(board.log.filter { $0.contains("setsid bash") }.count, 1)
    }

    func testShortDisconnectWithSameBootKeepsLogAndResumes() async {
        let board = runningBoard()
        let clock = SimClock()
        let path = "\(base)/progress.log"
        board.online = { [weak board] in
            if clock.now >= 50 { board?.files[path] = ScriptedBench.t06Log() }
            return !(10..<40).contains(clock.now)
        }
        var readings: [LongTestProgress] = []
        let r = await burnIn(board, clock) { readings.append($0) }
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertEqual(readings.compactMap(\.awayFor), [0, 10, 20])
        XCTAssertTrue(readings.contains { $0.phase.contains("离线") && $0.logTail.contains("PHASE_A_START") })
        XCTAssertTrue(readings.contains { $0.elapsed == 40 && $0.awayFor == nil && $0.phase.contains("第 1 段") })
        XCTAssertTrue(board.log.contains { $0.contains("/proc/42") })
        XCTAssertEqual(board.log.filter { $0.contains("setsid bash") }.count, 1)
    }

    func testChangedBootWithStaleProgressFailsAtFirstReconnect() async {
        let clock = SimClock()
        let board = runningBoard()
        let id = bootID
        board.online = { [weak board] in
            if clock.now >= 40 { board?.files[id] = "new-boot" }
            return !(10..<40).contains(clock.now)
        }
        let r = await burnIn(board, clock)
        XCTAssertEqual(clock.now, 40)
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertEqual(r.criteria.first { !$0.passed }?.name, "意外重启")
        XCTAssertTrue(r.evidence.contains { $0.body.contains("PHASE_A_START") })
        XCTAssertTrue(r.evidence.contains { $0.body.contains("9f8e-0001") && $0.body.contains("new-boot") })
        XCTAssertEqual(board.log.filter { $0.contains("setsid bash") }.count, 1)
    }

    func testRebootBetweenPollsWinsOverAStaleTerminalMarker() async {
        let clock = SimClock()
        let board = runningBoard()
        let id = bootID, path = "\(base)/progress.log"
        board.online = { [weak board] in
            if clock.now >= 10 {
                board?.files[id] = "new-boot"
                board?.files[path] = ScriptedBench.t06Log()
            }
            return true
        }
        let r = await burnIn(board, clock)
        XCTAssertEqual(clock.now, 10)
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertEqual(r.criteria.first?.name, "意外重启")
        XCTAssertFalse(r.evidence.contains { $0.body.contains("ALLDONE") })
    }

    func testSeparateLossesAreNotAddedAndASilentPhaseIsNotOffline() async {
        let clock = SimClock()
        let board = runningBoard()
        let path = "\(base)/progress.log"
        board.online = { [weak board] in
            if clock.now >= 900 { board?.files[path] = ScriptedBench.t06Log() }
            return !(10..<260).contains(clock.now) && !(270..<520).contains(clock.now)
        }
        var away: [Double] = []
        let r = await burnIn(board, clock) { if let t = $0.awayFor { away.append(t) } }
        XCTAssertEqual(r.verdict, .passed)
        XCTAssertEqual(away.filter { $0 == 0 }.count, 2)
        XCTAssertEqual(away.max(), 240)
        XCTAssertEqual(clock.now, 900)
    }

    func testADBListingWithoutWorkingShellDoesNotResetOfflineTime() async {
        let clock = SimClock()
        let board = runningBoard()
        let id = bootID
        board.online = { [weak board] in
            if clock.now >= 10 {
                board?.shellFailures = [(id, ScriptedBoardSession.timedOut())]
            }
            return clock.now == 0 || clock.now >= 30
        }
        let r = await burnIn(board, clock)
        XCTAssertEqual(clock.now, 320)
        XCTAssertTrue(r.condemnsMaterial)
        XCTAssertTrue(r.detail?.contains("失联") == true)
        XCTAssertFalse(r.detail?.contains("意外重启") == true)
    }

    func testInconclusivePIDProbeIsRetriedAfterReconnect() async {
        let clock = SimClock()
        let board = runningBoard()
        board.answers.insert(("[ -d /proc/42 ]", "no"), at: 0)
        board.online = { [weak board] in
            board?.shellFailures = clock.now == 20 ? [("/pid", ScriptedBoardSession.timedOut())] : []
            return clock.now != 10
        }
        let r = await burnIn(board, clock)
        XCTAssertEqual(clock.now, 30)
        guard case .interrupted = r.execution else { return XCTFail("No terminal marker") }
        XCTAssertNil(r.verdict)
    }

    func testFinishedDuringDropUsesTerminalMarkerEvenIfThePIDIsGone() async {
        let board = runningBoard()
        let clock = SimClock()
        let path = "\(base)/progress.log"
        board.online = { [weak board] in
            if clock.now >= 30 { board?.files[path] = ScriptedBench.t06Log() }
            return !(10..<30).contains(clock.now)
        }
        board.answers.insert(("[ -d /proc/42 ]", "no"), at: 0)
        let r = await burnIn(board, clock)
        XCTAssertEqual(clock.now, 30)
        XCTAssertEqual(r.verdict, .passed)
    }

    func testLosingOneBoardDoesNotStopTheOther() async {
        let lost = runningBoard(), healthy = ScriptedBench.board()
        let lostClock = SimClock()
        lost.online = { false }
        async let a = burnIn(lost, lostClock)
        async let b = burnIn(healthy, SimClock())
        let (first, second) = await (a, b)
        XCTAssertEqual(lostClock.now, 310)
        XCTAssertTrue(first.condemnsMaterial)
        XCTAssertTrue(first.evidence.contains { $0.body.contains("PHASE_A_START") })
        XCTAssertEqual(second.verdict, .passed)
    }
}
