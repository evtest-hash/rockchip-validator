import XCTest
@testable import ValidationCore
import ValidationSession

final class BatchSelectionTests: XCTestCase {
    func testDDRDurationUsesOnlyTheSelectedPhasesAndItems() {
        var draft = BatchSelection(model: .az05)
        draft.picked = []
        XCTAssertEqual(draft.resolvedItems.map(\.code), ["T01", "T02"])
        XCTAssertFalse(draft.hasLongRun)
        XCTAssertFalse(draft.needsImage)
        XCTAssertEqual(draft.estimatedDuration, "本次不含长测项")

        draft.picked = ["T06", "T07"]
        draft.burninPhases = [.fixedSat, .scalingMemtester]
        draft.setScale(\.burninSeconds, 60)
        draft.setScale(\.cycles, 0)
        XCTAssertEqual(draft.resolvedItems.map(\.code), ["T01", "T02", "T04", "T06", "T07"])
        XCTAssertTrue(draft.needsImage)
        XCTAssertTrue(draft.hasLongRun)
        XCTAssertEqual(draft.estimatedDuration, "拷机 2 分钟；休眠唤醒 1 次")
    }

    func testModelAndFlowChangesResetTheDraftAndKeepEMMCItemsLinked() throws {
        var draft = BatchSelection(model: .az05)
        draft.picked = []
        draft.burninPhases = [.fixedSat]
        draft.setScale(\.cycles, 5)
        draft.model = .az07
        XCTAssertEqual(draft.resolvedItems.map(\.code), TestItem.ddrItems.map(\.code))
        XCTAssertEqual(draft.burninPhases, Set(BurninPhase.allCases))
        XCTAssertEqual(draft.scale, .default)

        draft.flow = .emmc
        XCTAssertEqual(draft.resolvedItems.map(\.code), TestItem.emmcItems.map(\.code))
        draft.picked = ["E05"]
        draft.setScale(\.emmcTargetN, 2)
        let data = try JSONEncoder().encode(draft)
        let copy = try JSONDecoder().decode(BatchSelection.self, from: data)
        XCTAssertEqual(copy.resolvedItems.map(\.code), ["E01", "E05", "E06"])
        XCTAssertEqual(copy.estimatedDuration, "eMMC 拷机 2 次全盘写")
        draft.picked = ["E06"]
        XCTAssertEqual(draft.resolvedItems.map(\.code), ["E01"])
    }

    func testTheCountOfClaimedBoardsExcludesOtherModels() {
        let boards = [
            MaskromScan.Board(deviceID: "005-1.2", pid: "0x350a"),
            MaskromScan.Board(deviceID: "005-1.3", pid: "0x350a"),
            MaskromScan.Board(deviceID: "005-1.4", pid: "0x350e"),
        ]
        let available = BatchSelection(model: .az07).boards(boards, excluding: ["005-1.3", "005-1.4"])
        XCTAssertEqual(available.candidates, [boards[0]])
        XCTAssertEqual(available.claimed, 1)
        XCTAssertEqual(available.otherModel, 1)
    }
}
