import XCTest
@testable import ValidationCore

/// T07/T08 must never turn a host-side observation failure into a result about the board.
///
/// The 2 s probe samples the short online window every cycle, which also means the liveness
/// probes run much more often. These tests pin the three ways that could otherwise misread a
/// healthy board: a probe that could not run, a progress read caught by the reboot, and the
/// final rescue read that exists only to recover an answer already on the board.
final class BoardTestRobustnessTests: XCTestCase {

    private let t07 = "/userdata/az0x-ddr/t07_suspend"
    private let t08 = "/userdata/az0x-ddr/t08_reboot"
    private let initd = "/etc/init.d/S99-az0x-reboot"

    // MARK: - A probe that could not run is unknown, not a verdict

    func testARebootServiceProbeThatCannotRunIsUnknownNotDisarmed() async {
        let board = ScriptedBoardSession()
        board.shellFailures = [("[ -x ", ScriptedBoardSession.timedOut())]
        let bt = BoardTest(adb: board, directory: t08, payload: "", clock: SimClock())

        let armed = await bt.rebootServiceArmed(initd: initd)

        XCTAssertNil(armed, "命令没跑成，不能当成服务已停")
    }

    func testAPayloadProbeThatCannotRunIsUnknownNotDead() async {
        let board = ScriptedBoardSession()
        board.files["\(t07)/pid"] = "1234"
        board.shellFailures = [("[ -d /proc/1234 ]", ScriptedBoardSession.timedOut())]
        let bt = BoardTest(adb: board, directory: t07, payload: "", clock: SimClock())

        let alive = await bt.payloadAlive()

        XCTAssertNil(alive, "命令没跑成，不能当成脚本已退出")
    }

    func testTheLivenessProbeIsBoundedByTheShortTimeout() async {
        let board = ScriptedBoardSession()
        board.answers = [("[ -x ", "yes")]
        let bt = BoardTest(adb: board, directory: t08, payload: "", clock: SimClock())

        _ = await bt.rebootServiceArmed(initd: initd)

        let probe = board.shellTimeouts.first { $0.command.contains("[ -x ") }
        XCTAssertEqual(probe?.timeout, Thresholds.livenessProbeTimeoutSeconds,
                       "探测不能沿用 60 s，否则一次卡住会拖没采样窗口")
    }

    // MARK: - A failed read is not content

    func testAFailedProgressReadKeepsTheLastGoodLogForBoardGone() async {
        let clock = SimClock()
        let board = ScriptedBoardSession()
        let path = "\(t08)/progress.log"
        board.files[path] = "1000 INSTALLED\n1020 boot 1"
        var checks = 0
        board.online = { checks += 1; return checks <= 2 }
        var commands = 0
        board.advance = { board, _ in
            commands += 1
            // The first progress read succeeds; the second is caught by the reboot.
            if commands == 2 {
                board.shellFailures = [("cat \(path)", ScriptedBoardSession.timedOut())]
            }
        }
        let bt = BoardTest(adb: board, directory: t08, payload: "", clock: clock)

        let outcome = await bt.waitDone(doneMarker: "STOP", pollSeconds: 2,
                                        readTimeout: 10,
                                        patience: .whileTestIsRunning({ true }))

        guard case let .boardGone(_, lastLog) = outcome else {
            return XCTFail("应该按离线收尾：\(outcome)")
        }
        XCTAssertTrue(lastLog.contains("boot 1"),
                      "一次失败读不能覆盖最后一份好日志：\(lastLog)")
    }

    // MARK: - The rescue read is not a sampling read

    func testTheRescueReadGetsTheLongTimeout() async {
        let clock = SimClock()
        let board = ScriptedBoardSession()
        let path = "\(t08)/progress.log"
        board.files[path] = "1000 INSTALLED\n1020 boot 1"
        board.answers = [("[ -x ", "no")]
        let bt = BoardTest(adb: board, directory: t08, payload: "", clock: clock)

        let outcome = await bt.waitDone(doneMarker: "STOP", pollSeconds: 2,
                                        readTimeout: 10,
                                        patience: .whileTestIsRunning({
                                            await bt.rebootServiceArmed(initd: self.initd)
                                        }))

        guard case .stopped = outcome else {
            return XCTFail("应该由服务消失收尾：\(outcome)")
        }
        let catTimeouts = board.shellTimeouts
            .filter { $0.command.hasPrefix("cat \(path)") }
            .map(\.timeout)
        XCTAssertEqual(catTimeouts, [10, 10, 60],
                       "循环内两次 10 s，救援读必须回到 60 s：\(catTimeouts)")
    }

    // MARK: - The figures the items actually use

    func testTheProbeAndReadFiguresAreTheOnesTheItemsUse() {
        XCTAssertEqual(Thresholds.rebootProbeSeconds, 2)
        XCTAssertEqual(Thresholds.progressReadTimeoutSeconds, 10)
        XCTAssertEqual(Thresholds.livenessProbeTimeoutSeconds, 10)
    }
}
