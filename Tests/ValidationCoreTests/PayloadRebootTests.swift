import XCTest
@testable import ValidationCore

/// T07 and E05 must stay on the boot that launched their payload. The PID can be
/// reused on the next boot, even if adb never observed the device going away.
final class PayloadRebootTests: XCTestCase {
    private let boot = "/proc/sys/kernel/random/boot_id"

    private enum Scenario {
        case reusedPID, missingPID, deadPID, noDrop, lostLog, completedOnReturn, rebootAtRescue
        case sameBoot, temporaryReadFailure, noBootAtStart, noShell, unknownPID, slow
        case startupLost, firstPollLostLog, mixedLoss, badEnumeration, dropAtRescue
    }

    private func exercise(_ flow: ValidationFlow, _ scenario: Scenario) async throws {
        let suspend = flow == .ddr
        let code = suspend ? "T07" : "E05"
        let next = suspend ? "T08" : "E06"
        let dir = suspend ? "/userdata/az0x-ddr/t07_suspend" : ScriptedEmmc.burnin
        let path = dir + "/progress.log"
        let active = suspend ? "1000 SUSPEND_SUCCESS start=3" : "1000 START"
        let completion = active + (suspend
            ? "\n1015 cycle 1 rc=0 fail=0\n1015 SUSPEND_SUCCESS end=4\n1015 ALLDONE 1"
            : "\n1015 LOOP 1 written=15028MB\n1015 ALLDONE loops=1 written=15028MB")
        let clock = SimClock()
        let board = suspend ? ScriptedBench.board() : ScriptedEmmc.board()
        board.files[boot] = scenario == .noBootAtStart ? nil : "boot-A"
        board.files[path] = active
        board.files[dir + "/pid"] = "42"
        board.answers.append(("[ -d /proc/42 ]", "yes"))
        if scenario == .startupLost {
            board.advance = { b, _ in
                if b.log.last?.hasPrefix("setsid bash") == true {
                    b.shellFailures = [("progress.log", ScriptedBoardSession.timedOut())]
                }
            }
        }
        let step = suspend ? 2.0 : 30.0
        let back = suspend ? 20.0 : 120.0
        board.online = { [weak board] in
            guard let board, board.written[dir + "/run.sh"] != nil else { return true }
            let t = clock.now
            if t >= 900 { // Bound the regression itself if the original hang returns.
                board.shellFailures = []
                board.files[path] = active + "\n1900 ABORTED TEST_LIMIT"
                return true
            }
            if scenario == .firstPollLostLog {
                board.files[self.boot] = "boot-B"
                board.files[path] = nil
                return true
            }
            guard t > 0 else { return true }
            switch scenario {
            case .noDrop:
                board.files[self.boot] = "boot-B"
            case .noShell:
                board.shellFailures = [("", ScriptedBoardSession.timedOut())]
            case .badEnumeration:
                return nil
            case .mixedLoss:
                board.shellFailures = [("", ScriptedBoardSession.timedOut())]
                return t <= 270
            case .unknownPID:
                board.files[dir + "/pid"] = nil
            case .temporaryReadFailure:
                if t < back { board.shellFailures = [(self.boot, ScriptedBoardSession.timedOut())] }
                else { board.shellFailures = []; board.files[path] = completion }
            case .slow:
                if t >= 650 { board.files[path] = completion }
            case .noBootAtStart:
                board.files[path] = completion
            case .rebootAtRescue, .dropAtRescue:
                if board.log.last?.hasPrefix("[ -d /proc/42 ]") == true {
                    if scenario == .dropAtRescue && t == step { return false }
                    board.files[self.boot] = "boot-B"
                }
                board.answers.insert(("[ -d /proc/42 ]", "no"), at: 0)
            default:
                if t < back { return false }
                if scenario != .sameBoot { board.files[self.boot] = "boot-B" }
                switch scenario {
                case .sameBoot, .completedOnReturn: board.files[path] = completion
                case .deadPID: board.answers.insert(("[ -d /proc/42 ]", "no"), at: 0)
                case .missingPID: board.files[dir + "/pid"] = nil
                case .lostLog: board.files[path] = nil
                default: break
                }
            }
            return true
        }

        let items = suspend ? TestItem.ddrItems : TestItem.emmcItems
        let plan = RunPlan(batchID: "reboot", model: .az08, flow: flow, items: Array(items.suffix(2)),
                           burninPhases: [], deviceID: "", boardSerial: board.serial,
                           scale: .init(burninSeconds: 1, cycles: 1, emmcTargetN: 1))
        let validator = Validator(plan: plan, tool: ScriptedMaskromTool(), boardSession: { _ in board },
                                  flashTool: nil, clock: clock)
        var finished = -1.0
        let run = await validator.run { event in
            if case let .itemFinished(item, _) = event, item.code == code { finished = clock.now }
        }
        let r = try XCTUnwrap(run.results[code])
        let context = "\(code) \(scenario): \(r.label) \(r.detail ?? "") at \(finished)s"
        switch scenario {
        case .sameBoot, .temporaryReadFailure, .slow:
            XCTAssertEqual(r.verdict, .passed, context)
            XCTAssertNotNil(run.results[next], context)
            XCTAssertLessThan(finished, 900, context)
            return
        case .noBootAtStart:
            XCTAssertNil(r.verdict, context)
            XCTAssertFalse(board.written.keys.contains(dir + "/run.sh"), context)
        case .startupLost:
            XCTAssertNil(r.verdict, context)
            XCTAssertLessThan(finished, 30, context)
        case .completedOnReturn:
            XCTAssertNil(r.verdict, context)
            XCTAssertEqual(finished, back, context)
            XCTAssertTrue(r.evidence.contains { $0.body.contains("ALLDONE") }, context)
        case .noShell, .unknownPID, .mixedLoss, .badEnumeration:
            XCTAssertNil(r.verdict, context)
            XCTAssertGreaterThan(finished, 300, context)
            XCTAssertLessThanOrEqual(finished, 300 + 2 * step, context)
        default:
            XCTAssertTrue(r.condemnsMaterial, context)
            XCTAssertTrue(r.criteria.contains { $0.name == "意外重启" && !$0.passed }, context)
            XCTAssertTrue(r.evidence.contains { $0.body.contains("boot-A") && $0.body.contains("boot-B") }, context)
            if scenario == .firstPollLostLog {
                XCTAssertTrue(r.evidence.contains { $0.body == active }, context)
                XCTAssertEqual(finished, 0, context)
            } else if scenario == .dropAtRescue {
                XCTAssertEqual(finished, 2 * step, context)
            } else {
                XCTAssertEqual(finished, scenario == .noDrop || scenario == .rebootAtRescue ? step : back, context)
            }
        }
        XCTAssertEqual(run.stoppedAt, code, context)
        XCTAssertFalse(run.results.keys.contains(next), context)
    }

    func testChangedBootStopsBeforeTheNextItem() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            for scenario in [Scenario.reusedPID, .missingPID, .deadPID, .noDrop, .lostLog, .rebootAtRescue,
                             .firstPollLostLog, .dropAtRescue] {
                try await exercise(flow, scenario)
            }
        }
    }

    func testCompletionFirstSeenOnAnotherBootIsInconclusive() async throws {
        for flow in [ValidationFlow.ddr, .emmc] { try await exercise(flow, .completedOnReturn) }
    }

    func testShortInterruptionsAndLongValidWorkContinue() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            for scenario in [Scenario.sameBoot, .temporaryReadFailure, .slow] {
                try await exercise(flow, scenario)
            }
        }
    }

    func testMissingEvidenceStopsWithoutCondemningTheBoard() async throws {
        for flow in [ValidationFlow.ddr, .emmc] {
            for scenario in [Scenario.noBootAtStart, .startupLost, .noShell, .unknownPID, .mixedLoss, .badEnumeration] {
                try await exercise(flow, scenario)
            }
        }
    }
}
