#if os(Linux)
import Foundation
import Glibc

/// A cold adb client forks a long-lived server. It can inherit Foundation.Process's
/// exit notification socket, so wait for the client PID directly instead.
enum LinuxAdbProcess {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                    environment: [String: String], output: FileHandle? = nil) async -> ShellResult {
        let start = Monotonic.now
        var stdout = Data(), stderr = Data()
        var timedOut = false
        func result(_ code: Int32, error: String? = nil) -> ShellResult {
            ShellResult(exitCode: code, stdout: String(decoding: stdout),
                        stderr: error ?? String(decoding: stderr), duration: Monotonic.now - start,
                        timedOut: timedOut, cancelled: Task.isCancelled, outputTruncated: false)
        }
        guard !Task.isCancelled else { return result(-1) }

        let out = Pipe(), err = Pipe()
        let pid: pid_t
        do {
            pid = try spawn(executable, arguments, environment,
                            stdout: (output ?? out.fileHandleForWriting).fileDescriptor,
                            stderr: err.fileHandleForWriting.fileDescriptor)
        } catch {
            return result(-1, error: "\(executable): \(error.localizedDescription)")
        }
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        // We are the only reader. Drain just the bytes already queued so a
        // descendant holding a writer open cannot delay timeout or completion.
        var buffer = [UInt8](repeating: 0, count: 32768)
        func drain(_ pipe: Pipe, into data: inout Data) -> Bool {
            let fd = pipe.fileHandleForReading.fileDescriptor
            var pending: Int32 = 0
            guard ioctl(fd, UInt(FIONREAD), &pending) == 0, pending > 0 else { return false }
            while pending > 0 {
                let count = read(fd, &buffer, min(buffer.count, Int(pending)))
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
                pending -= Int32(count)
            }
            return true
        }

        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == -1 {
                if errno == EINTR { continue }
                return result(-1, error: String(cString: strerror(errno)))
            }
            let gotOut = drain(out, into: &stdout)
            let gotErr = drain(err, into: &stderr)
            if waited == pid { break }
            if Task.isCancelled || Monotonic.elapsed(since: start, exceeds: timeout) {
                timedOut = !Task.isCancelled
                // Only the client belongs to this request. Leave the shared adb server alone.
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                return result(-1)
            }
            if !gotOut && !gotErr { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        // Linux wait status stores the terminating signal in the low seven bits.
        let signal = status & 0x7f
        return result(signal == 0 ? status >> 8 : 128 + signal)
    }

    private static func spawn(_ executable: String, _ arguments: [String],
                              _ environment: [String: String], stdout: Int32, stderr: Int32) throws -> pid_t {
        func check(_ error: Int32) throws {
            if error != 0 { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        }
        var actions = posix_spawn_file_actions_t()
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        try check(posix_spawn_file_actions_addclosefrom_np(&actions, 3))

        // Dispatch workers block SIGTERM. The adb server must still receive it
        // when systemd stops the service.
        var attrs = posix_spawnattr_t()
        try check(posix_spawnattr_init(&attrs))
        defer { posix_spawnattr_destroy(&attrs) }
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attrs, &mask))
        try check(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSIGMASK)))

        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for ptr in argv { free(ptr) }
            for ptr in envp { free(ptr) }
        }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attrs, &argv, &envp))
        return pid
    }
}
#endif
