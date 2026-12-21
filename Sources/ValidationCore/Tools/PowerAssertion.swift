import Foundation
#if os(Linux)
import Glibc
#endif

/// Holds off system sleep for the lifetime of a validation run.
final class PowerAssertion {

    #if os(Linux)
    private var inhibitor: Process?
    private var input: FileHandle?

    func begin(reason: String) {
        // Containers and headless hosts without logind can still run validations.
        guard inhibitor == nil,
              FileManager.default.fileExists(atPath: "/run/systemd/seats"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/systemd-inhibit") else { return }

        // cat exits on EOF, even if the validator crashes. No other tool should
        // inherit our writer and keep the inhibitor alive.
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC) != -1 else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-inhibit")
        // Match macOS idleSystemSleepDisabled. Blocking an explicit suspend
        // requires interactive authorization for a headless service account.
        process.arguments = ["--no-ask-password", "--what=idle", "--who=rockchip-validator",
                             "--why=\(reason)", "/usr/bin/cat"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            inhibitor = process
            input = writer
        } catch {
            try? writer.close()
        }
    }

    func end() {
        try? input?.close()
        input = nil
        inhibitor = nil
    }

    var isActive: Bool { inhibitor?.isRunning == true }
    #else
    private var token: NSObjectProtocol?

    /// Uses `ProcessInfo.beginActivity` rather than a `caffeinate` child process.
    func begin(reason: String) {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [
                .idleSystemSleepDisabled,      // no idle system sleep
                .userInitiated,                // exempt from App Nap throttling
                .automaticTerminationDisabled, // do not terminate us when we look idle
            ],
            reason: reason)
    }

    /// Display sleep is not prevented.
    func end() {
        guard let token else { return }
        ProcessInfo.processInfo.endActivity(token)
        self.token = nil
    }

    var isActive: Bool { token != nil }
    #endif

    deinit { end() }
}

/// A monotonic clock that does not count time spent asleep.
enum Monotonic {
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Whether `seconds` of awake time have elapsed since `start`.
    static func elapsed(since start: TimeInterval, exceeds seconds: TimeInterval) -> Bool {
        now - start > seconds
    }
}
