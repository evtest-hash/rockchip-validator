#if os(macOS)
import XCTest
@testable import RockchipValidator
@testable import ValidationCore
@testable import ValidationSession

@MainActor
final class AppStateTests: XCTestCase {
    func testChangingModelClearsBoardsThatNoLongerMatch() {
        let app = AppState()
        app.selection.model = .az07
        app.attached = [MaskromScan.Board(deviceID: "005-1.2", pid: "0x350a")]
        app.newBatch()
        XCTAssertFalse(app.confirmed.isEmpty)
        app.selection.model = .az08
        XCTAssertTrue(app.confirmed.isEmpty)
    }

    func testRefreshDuringImagePreparationKeepsAttachedBoardsForRetry() async throws {
        let first = MaskromScan.Board(deviceID: "005-1.2", pid: "0x350a")
        let second = MaskromScan.Board(deviceID: "005-1.3", pid: "0x350a")
        let session = BatchSession(prepare: { model, _ in
            throw ImageSupply.Failure.noImage(model)
        }, execute: { _, _, _ in XCTFail("No image was prepared") })
        let app = AppState(session: session)
        app.selection.model = .az07
        app.attached = [first, second]
        app.newBatch()
        XCTAssertEqual(app.confirmed, [first.deviceID, second.deviceID])

        do {
            _ = try await session.start(app.selection, confirmed: app.confirmed, attached: app.attached) { _ in
                XCTAssertTrue(app.candidates.isEmpty)
                app.attached = [first]
            }
            XCTFail("Expected missing image")
        } catch ImageSupply.Failure.noImage {
            XCTAssertEqual(app.confirmed, [first.deviceID])
            XCTAssertEqual(app.candidates, [first])
        }
    }
}
#endif
