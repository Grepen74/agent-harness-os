import Darwin
import Foundation

extension ProcessRunner {
    /// For short synchronous probes; never waits for work on Swift's cooperative executor.
    static func runSynchronously(_ executable: String, _ arguments: [String], in directory: URL,
                                 timeout: Duration, environmentPolicy: EnvironmentPolicy,
                                 environment: [String: String] = [:]) throws -> Result {
        let log = FileManager.default.temporaryDirectory.appending(path: "agentos-\(UUID().uuidString).log")
        let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer {
            close(fd)
            try? FileManager.default.removeItem(at: log)
        }
        let pid = try spawn(executable, arguments, in: directory, environmentPolicy: environmentPolicy,
                            environment: environment, output: fd)
        let deadline = ContinuousClock.now + timeout
        var timedOut = false
        var waitError: POSIXError?
        while true {
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1, errno != EINTR {
                waitError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                break
            }
            if info.si_pid == pid { break }
            if ContinuousClock.now >= deadline {
                timedOut = true
                break
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        // Keep the PID reserved until the process group has been stopped.
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { throw waitError ?? POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        if let waitError { throw waitError }
        let signal = status & 0x7f
        let bytes = try Data(contentsOf: log)
        return Result(status: timedOut ? SIGKILL : (signal == 0 ? (status >> 8) & 0xff : signal),
                      output: String(decoding: bytes, as: UTF8.self), outputBytes: bytes,
                      crashSignal: timedOut ? SIGKILL : (signal == 0 ? nil : signal),
                      idleTimedOut: false, timedOut: timedOut)
    }
}
