import XCTest
@testable import ValidationCore
@testable import ValidationSession
#if os(macOS)
import Combine
#endif

@MainActor
final class BenchTests: XCTestCase {
    func testFlashStallClearsOnProgressAndWhileWaitingForBoot() async throws {
        for (flow, items, code) in [(ValidationFlow.ddr, TestItem.ddrItems, "T04"),
                                    (.emmc, TestItem.emmcItems, "E01")] {
            let plan = RunPlan(batchID: "batch", model: .az07, flow: flow, items: items,
                               burninPhases: [], deviceID: "005-1.2")
            let bench = Bench(deviceID: plan.deviceID, plan: plan)
            bench.apply(.itemStarted(try XCTUnwrap(bench.item(code))))
            let past = Date().addingTimeInterval(-Thresholds.flashIdleLimitSeconds - 1)
            var step = StepProgress(metric: .percent, code: code, label: "刷入镜像", done: 10, total: 100)
            bench.apply(.step(step), at: past)
            bench.apply(.step(step))
            XCTAssertEqual(bench.chipTitle, "刷写无进度")
            XCTAssertTrue(bench.stateText.contains("最后活跃"))
            XCTAssertTrue(bench.isRunning)

            step.done = 11
            bench.apply(.step(step))
            XCTAssertEqual(bench.chipTitle, "验证中")
            bench.apply(.step(.init(metric: .seconds, code: code, label: "等待板子启动",
                                   done: 1, total: 60)), at: past)
            XCTAssertFalse(bench.isFlashStalled)
        }
    }

    func testClaimIsAtomicAndReleaseIsPerSocket() async {
        let registry = BenchRegistry()
        XCTAssertTrue(registry.take(["a", "b"]))
        XCTAssertFalse(registry.take(["c", "b"]))
        XCTAssertEqual(registry.inUse, ["a", "b"])
        XCTAssertFalse(registry.take(["c", "c"]))
        XCTAssertTrue(registry.take(["c"]))
        registry.release("b")
        XCTAssertTrue(registry.take(["b"]))
        XCTAssertFalse(registry.take(["a"]))
    }

    func testEventsAdvanceOneBoardAndClearThePreviousItemsProgress() async throws {
        let items = TestItem.ddrItems.filter { ["T04", "T06", "T07"].contains($0.code) }
        let batch = Batch(batchID: "batch", model: .az07, flow: .ddr, items: items,
                          burninPhases: [], deviceIDs: ["005-1.2", "005-1.3"], folder: nil)
        let bench = try XCTUnwrap(batch.bench("005-1.2"))
        let other = try XCTUnwrap(batch.bench("005-1.3"))
        bench.apply(.waitingForBoard(deviceID: bench.deviceID))
        XCTAssertEqual(bench.stateText, "等待设备")
        XCTAssertEqual(bench.processTarget, .summary)
        XCTAssertEqual(bench.displayState(of: "T04"), .pending)

        let flash = try XCTUnwrap(bench.item("T04"))
        bench.apply(.itemStarted(flash))
        let step = StepProgress(metric: .percent, code: flash.code, label: "刷入镜像", done: 75, total: 100)
        bench.apply(.step(step))
        XCTAssertEqual(bench.stepProgress(of: flash.code), step)
        XCTAssertEqual(bench.stateText, "T04 刷机")
        XCTAssertEqual(bench.processTarget, .item("T04"))
        var flashed = ItemResult(code: flash.code)
        flashed.criteria = [.equals("exit", 0, 0)]
        flashed.conclude()
        bench.apply(.itemFinished(flash, flashed))
        XCTAssertNil(bench.stepProgress(of: flash.code))
        XCTAssertEqual(bench.stateText, "准备中")
        bench.apply(.boardBound(serial: "1234", identity: "AZ07"))

        let burn = try XCTUnwrap(bench.item("T06"))
        bench.apply(.itemStarted(burn))
        let progress = LongTestProgress(phase: "A", elapsed: 30, scale: .duration(60), awayFor: 600)
        bench.apply(.longTest(code: burn.code, progress))
        XCTAssertFalse(bench.isFlashStalled)
        XCTAssertEqual(bench.displayState(of: flash.code), .done(.passed))
        XCTAssertEqual(bench.displayState(of: burn.code), .running)
        XCTAssertEqual(bench.longProgress(of: burn.code), progress)
        XCTAssertEqual(bench.processTarget, .item("T06"))
        var failed = ItemResult(code: burn.code)
        failed.criteria = [.equals("errors", 1, 0)]
        failed.conclude()
        bench.apply(.itemFinished(burn, failed))
        let run = Run(schemaVersion: Run.currentSchema, runID: bench.plan.runID, batchID: batch.batchID,
                      model: batch.model, flow: batch.flow,
                      board: .init(serial: "1234", cpuid: nil, chipVariant: nil, socket: bench.deviceID,
                                   reported: "AZ07", uptimeAtBind: nil),
                      burninPhases: [], scale: bench.plan.scale, items: items, results: bench.results,
                      startedAt: bench.startedAt, finishedAt: Date(), stoppedAt: burn.code,
                      toolVersions: [], appVersion: "test")
        bench.apply(.finished(run))

        XCTAssertNil(bench.longProgress(of: burn.code))
        XCTAssertNil(bench.runningCode)
        XCTAssertEqual(bench.ending, .failed("T06"))
        XCTAssertEqual(bench.chipTitle, "已结束")
        XCTAssertEqual(bench.processTarget, .item("T06"))
        XCTAssertEqual(bench.displayState(of: "T07"), .notRun)
        XCTAssertEqual(batch.finishedCount, 1)
        XCTAssertTrue(batch.isRunning)
        XCTAssertNil(other.serial)
        XCTAssertTrue(other.results.isEmpty)
        other.refuse("板卡不在 maskrom")
        XCTAssertEqual(other.ending, .noResult("板卡不在 maskrom"))
        XCTAssertEqual(other.chipTitle, "未得结果")
        XCTAssertNil(other.run)
        XCTAssertEqual(batch.finishedCount, 2)
        XCTAssertFalse(batch.isRunning)
    }

    #if os(macOS)
    func testSwiftUIReceivesProgressAndSelectionChanges() async {
        let plan = RunPlan(batchID: "batch", model: .az07, flow: .ddr, items: TestItem.ddrItems,
                           burninPhases: [], deviceID: "005-1.2")
        let bench = Bench(deviceID: plan.deviceID, plan: plan)
        var changes = 0
        let observer = bench.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }

        bench.apply(.itemStarted(plan.items[0]))
        XCTAssertEqual(changes, 1)
        bench.selection = .item(plan.items[0].code)
        XCTAssertEqual(changes, 2)
    }
    #endif
}
