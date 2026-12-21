import XCTest
@testable import ValidationCore

final class ShellTests: XCTestCase {
    func testLargeInputAndBothOutputPipes() async {
        let input = String(repeating: "x", count: 512 * 1024)
        let result = await Shell.run("/bin/sh", ["-c", """
            dd if=/dev/zero bs=262144 count=1 2>/dev/null
            dd if=/dev/zero bs=262144 count=1 >&2 2>/dev/null
            exec /bin/cat
            """], timeout: 10, stdin: input)
        XCTAssertTrue(result.ok)
        XCTAssertFalse(result.outputTruncated)
        XCTAssertEqual(result.stderr.utf8.count, 262144)
        XCTAssertEqual(result.stdout.utf8.count, 262144 + input.utf8.count)
        XCTAssertTrue(result.stdout.hasSuffix(input))
    }

    func testTimeoutStopsACommand() async {
        let result = await Shell.run("/bin/sleep", ["15"], timeout: 0.1)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.cancelled)
        XCTAssertFalse(result.ok)
        XCTAssertLessThan(result.duration, 10)
    }

    func testAlreadyCancelledTaskDoesNotLaunchACommand() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await Shell.run("/bin/echo", ["started"])
        }
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.exitCode, -1)
        XCTAssertTrue(result.stdout.isEmpty)
    }

    func testCancellationStopsARunningCommand() async {
        let started = expectation(description: "child wrote to stdout")
        let task = Task {
            await Shell.run("/bin/sh", ["-c", "echo ready; exec /bin/sleep 15"], timeout: 10) { _ in
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.ok)
    }
}
