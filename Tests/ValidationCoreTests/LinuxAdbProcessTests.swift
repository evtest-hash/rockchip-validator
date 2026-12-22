#if os(Linux)
import XCTest
@testable import ValidationCore

final class LinuxAdbProcessTests: XCTestCase {
    func testClientReturnsWhileItsServerKeepsRunning() async {
        // Like a cold adb start, the server outlives the client and redirects stdio.
        let result = await LinuxAdbProcess.run("/bin/sh", ["-c", """
            /bin/sleep 3 </dev/null >/dev/null 2>&1 &
            printf 'ready'
            """], timeout: 2, environment: [:])
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.stdout, "ready")
        XCTAssertLessThan(result.duration, 2)
    }

    func testStatusAndSeparateStreams() async {
        let result = await LinuxAdbProcess.run("/bin/sh", ["-c", """
            printf '%s' "$ANDROID_ADB_SERVER_PORT"
            printf 'offline' >&2
            exit 17
            """], timeout: 5, environment: ["ANDROID_ADB_SERVER_PORT": "15037"])
        XCTAssertEqual(result.exitCode, 17)
        XCTAssertEqual(result.stdout, "15037")
        XCTAssertEqual(result.stderr, "offline")
        XCTAssertFalse(result.ok)
    }

    func testTimeoutStopsClient() async {
        let result = await LinuxAdbProcess.run("/bin/sleep", ["5"], timeout: 0.1, environment: [:])
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.cancelled)
        XCTAssertFalse(result.ok)
        XCTAssertLessThan(result.duration, 4)
    }

    func testClientCanReceiveServiceStop() async {
        let result = await LinuxAdbProcess.run("/bin/sh", ["-c", "kill -TERM $$; exit 0"],
                                               timeout: 2, environment: [:])
        XCTAssertEqual(result.exitCode, 128 + SIGTERM)
    }

    func testOutputLargerThanBothPipes() async {
        let result = await LinuxAdbProcess.run("/bin/sh", ["-c", """
            head -c 262144 /dev/zero
            head -c 262144 /dev/zero >&2
            """], timeout: 5, environment: [:])
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.stdout.utf8.count, 262144)
        XCTAssertEqual(result.stderr.utf8.count, 262144)
    }

    func testCancellationStopsRunningClient() async {
        let started = expectation(description: "client wrote to stdout")
        let pipe = Pipe()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            if !handle.availableData.isEmpty { started.fulfill() }
        }
        let task = Task {
            await LinuxAdbProcess.run("/bin/sh", ["-c", "echo ready; exec /bin/sleep 8"],
                                      timeout: 6, environment: [:], output: pipe.fileHandleForWriting)
        }
        await fulfillment(of: [started], timeout: 3)
        pipe.fileHandleForReading.readabilityHandler = nil
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.ok)
        XCTAssertLessThan(result.duration, 6)
    }

    func testExecOutPreservesBinaryData() async throws {
        let pipe = Pipe()
        let result = await LinuxAdbProcess.run("/bin/sh", ["-c", #"printf '\000\377A\r\n'; echo log >&2"#],
                                               timeout: 5, environment: [:], output: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        XCTAssertTrue(result.ok)
        XCTAssertEqual(try pipe.fileHandleForReading.readToEnd(), Data([0, 255, 65, 13, 10]))
    }
}
#endif
