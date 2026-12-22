import XCTest
@testable import ValidationCore
@testable import ValidationSession

@MainActor
final class BatchSessionTests: XCTestCase {
    private let boards = [
        MaskromScan.Board(deviceID: "005-1.2-2207-350A-NA", pid: "0x350a"),
        MaskromScan.Board(deviceID: "005-1.3-2207-350A-NA", pid: "0x350a"),
        MaskromScan.Board(deviceID: "005-1.4-2207-350E-NA", pid: "0x350e"),
    ]
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func testImageFailureReleasesEveryClaimWithoutStartingAnyBoard() async throws {
        let ids = Set(boards.prefix(2).map(\.deviceID))
        let progress = BatchSession.ImageFetch.fetching(asset: "AZ07.img", done: 1, total: 2)
        let session = BatchSession(prepare: { model, update in
            update(progress)
            throw ImageSupply.Failure.noImage(model)
        }, execute: { _, _, _ in XCTFail("未取得镜像时不能启动板卡") })
        var updates: [BatchSession.ImageFetch] = []
        do {
            _ = try await session.start(BatchSelection(model: .az07), confirmed: ids,
                                        attached: boards, root: root) { state in
                XCTAssertEqual(session.inUse, ids)
                updates.append(state)
            }
            XCTFail("缺少镜像时不应创建批次")
        } catch ImageSupply.Failure.noImage(let model) {
            XCTAssertEqual(model, .az07)
        }
        XCTAssertEqual(updates, [.asking, progress])
        XCTAssertTrue(session.inUse.isEmpty)
        XCTAssertTrue(RunStore.past(in: root).isEmpty)
    }

    func testJoiningAnImageDownloadReceivesCurrentAndFutureProgress() async {
        let current = BatchSession.ImageFetch.fetching(asset: "AZ07.img", done: 1, total: 3)
        let next = BatchSession.ImageFetch.fetching(asset: "AZ07.img", done: 2, total: 3)
        let downloading = expectation(description: "镜像只下载一次")
        let observed = expectation(description: "首批已收到下载进度")
        let joined = expectation(description: "第二批在下载恢复前收到当前进度")
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let session = BatchSession(prepare: { model, update in
            downloading.fulfill()
            update(current)
            for await _ in gate {}
            update(next)
            throw ImageSupply.Failure.noImage(model)
        }, execute: { _, _, _ in XCTFail("未取得镜像时不能启动板卡") })
        var first: [BatchSession.ImageFetch] = []
        var second: [BatchSession.ImageFetch] = []
        let selection = BatchSelection(model: .az07)
        let original = Task {
            try? await session.start(selection, confirmed: [boards[0].deviceID],
                                     attached: boards, root: root) { state in
                first.append(state)
                if state == current { observed.fulfill() }
            }
        }
        await fulfillment(of: [downloading, observed], timeout: 5)
        let joining = Task {
            try? await session.start(selection, confirmed: [boards[1].deviceID],
                                     attached: boards, root: root) { state in
                second.append(state)
                if state == current { joined.fulfill() }
            }
        }
        await fulfillment(of: [joined], timeout: 5)
        resume.finish()
        _ = await original.value
        _ = await joining.value
        XCTAssertEqual(first, [.asking, current, next])
        XCTAssertEqual(second, first)
        XCTAssertTrue(session.inUse.isEmpty)
    }

    func testOverlappingBatchesShareOnlyTheSameModelsImageAndReleaseOnError() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // Keep the validators alive until all the batches have started.
        let (gate, release) = AsyncStream<Void>.makeStream()
        let ready = Task { for await _ in gate {} }
        defer { release.finish() }
        let session = BatchSession(prepare: { model, _ in
            let url = URL(fileURLWithPath: "/\(model.code)-\(UUID().uuidString).img")
            return PreparedImage(url: url, asset: url.lastPathComponent, digestVerified: true)
        }, execute: { _, _, _ in
            await ready.value
            throw BatchSession.Failure.toolsMissing
        })
        func start(_ model: BoardModel, _ index: Int) async throws -> Batch {
            try await session.start(BatchSelection(model: model), confirmed: [boards[index].deviceID],
                                    attached: boards, root: root)
        }
        let finished = expectation(description: "每批结束一次")
        finished.expectedFulfillmentCount = 3
        session.onBatchFinished = { finished.fulfill() }
        let first = try await start(.az07, 0)
        let second = try await start(.az07, 1)
        let third = try await start(.az08, 2)
        XCTAssertNotEqual(first.batchID, second.batchID)
        XCTAssertNotEqual(first.folder, second.folder)
        let image = try XCTUnwrap(first.benches.first?.plan.image)
        XCTAssertEqual(second.benches.first?.plan.image, image)
        XCTAssertTrue(image.asset.hasPrefix("AZ07-"))
        XCTAssertTrue(try XCTUnwrap(third.benches.first?.plan.image).asset.hasPrefix("AZ08-"))
        do {
            _ = try await start(.az07, 0)
            XCTFail("同一插座不能重复启动")
        } catch BatchSession.Failure.unavailable {}
        XCTAssertEqual(session.inUse, Set(boards.map(\.deviceID)))

        release.finish()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(session.inUse.isEmpty)
        XCTAssertEqual(first.benches.first?.refusedWhy, BatchSession.Failure.toolsMissing.errorDescription)
        let retried = expectation(description: "工位归还后可再次启动")
        session.onBatchFinished = { retried.fulfill() }
        let retry = try await start(.az07, 0)
        XCTAssertNotEqual(retry.benches.first?.plan.image, image)
        await fulfillment(of: [retried], timeout: 5)
    }

    func testMaskromOnlyRunPublishesOrderedEventsAndArchivesBeforeCompletion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var selection = BatchSelection(model: .az07)
        selection.picked = []
        let session = BatchSession(prepare: { _, _ in
            XCTFail("仅执行 MASKROM 项时不应下载镜像")
            throw BatchSession.Failure.toolsMissing
        }, execute: { plan, _, send in
            XCTAssertNil(plan.image)
            var results: [String: ItemResult] = [:]
            for item in plan.items {
                send(.itemStarted(item))
                var result = ItemResult(code: item.code)
                if !item.isRecordOnly { result.criteria = [.equals("exit", 0, 0)] }
                result.conclude()
                results[item.code] = result
                send(.itemFinished(item, result))
            }
            let run = Run(schemaVersion: Run.currentSchema, runID: plan.runID, batchID: plan.batchID,
                          model: plan.model, flow: plan.flow,
                          board: .init(serial: "1234", cpuid: nil, chipVariant: nil, socket: plan.deviceID,
                                       reported: nil, uptimeAtBind: nil),
                          burninPhases: [], scale: plan.scale, items: plan.items, results: results,
                          startedAt: Date(), finishedAt: Date(), stoppedAt: nil,
                          toolVersions: [], appVersion: "test")
            send(.finished(run))
        })
        let finished = expectation(description: "归档完成")
        var states: [String] = []
        session.onChange = { bench in
            states.append(bench.runningCode ?? (bench.isFinished ? "done" : "\(bench.results.count)"))
        }
        session.onBatchFinished = { [root] in
            XCTAssertEqual(RunStore.past(in: root).count, 1)
            finished.fulfill()
        }
        let id = boards[0].deviceID
        let batch = try await session.start(selection, confirmed: [id], attached: boards, root: root)
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(states, ["T01", "1", "T02", "2", "T03", "3", "done"])
        XCTAssertTrue(session.inUse.isEmpty)
        let bench = try XCTUnwrap(batch.bench(id))
        let archived = try XCTUnwrap(RunStore.past(in: root).first?.runs.first)
        XCTAssertEqual(archived.run.runID, bench.plan.runID)
        XCTAssertEqual(archived.run.board.socket, id)
        XCTAssertEqual(archived.run.passedItems.map(\.code), ["T02", "T03"])
        let url = try XCTUnwrap(archived.reportURL)
        XCTAssertEqual(url.resolvingSymlinksInPath(), bench.reportURL?.resolvingSymlinksInPath())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), ReportRenderer.render(archived.run))
    }
}
