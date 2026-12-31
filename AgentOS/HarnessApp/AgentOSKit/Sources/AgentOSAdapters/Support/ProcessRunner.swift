import AgentOSCore
import Darwin
import Foundation

/// Runs a command line tool and collects its output.
public enum ProcessRunner {
    public enum EnvironmentPolicy: Sendable {
        case harness
        case agent(allowlist: [String])
    }

    @TaskLocal public static var inheritedEnvironment: [String: String]?
    @TaskLocal public static var observeLaunch: (@Sendable (String, [String], EnvironmentPolicy) -> Void)?

    public struct Result: Sendable {
        public let status: Int32
        public let output: String
        let outputBytes: Data
        public let crashSignal: Int32?
        public let idleTimedOut: Bool
        public let timedOut: Bool
        /// Ended by its `StallWatch`: how long it had been quiet since the marker line.
        public var stalledFor: Duration?
        public var stalled: Bool { stalledFor != nil }

        init(status: Int32, output: String, outputBytes: Data? = nil, crashSignal: Int32?,
             idleTimedOut: Bool, timedOut: Bool, stalledFor: Duration? = nil) {
            self.status = status
            self.output = output
            self.outputBytes = outputBytes ?? Data(output.utf8)
            self.crashSignal = crashSignal
            self.idleTimedOut = idleTimedOut
            self.timedOut = timedOut
            self.stalledFor = stalledFor
        }
    }

    /// Ends a command that has gone quiet right after a line starting with `marker` (leading spaces aside), e.g. a
    /// tool that said it's retrying and never came back. Any other output disarms it again. A command still quiet
    /// after the marker when its overall time runs out counts as stalled too.
    public struct StallWatch: Sendable {
        public var marker: String
        public var limit: Duration
        public init(marker: String, limit: Duration) {
            self.marker = marker
            self.limit = limit
        }
    }

    /// Whether a `StallWatch` is armed: the last output with any text in it, a line still being written included,
    /// is the marker line.
    struct StallState: Sendable {
        let marker: String
        private(set) var armed = false
        init(marker: String) { self.marker = marker }

        mutating func observe(endedLines: [String], partialLine: String) {
            guard let last = (endedLines + [partialLine]).last(where: { !$0.allSatisfy(\.isWhitespace) }) else { return }
            armed = last.drop { $0.isWhitespace }.hasPrefix(marker)
        }

        func hasStalled(quietFor idle: Duration, limit: Duration, outOfTime: Bool) -> Bool {
            armed && (idle >= limit || outOfTime)
        }
    }

    /// - `log`: a file to write the output to as it comes, e.g. to follow it live, which is kept afterwards.
    ///   Without one, the output goes to a temporary file.
    /// - `appendToLog`: adds to the end of `log` instead of starting it over.
    /// - `environmentPolicy`: selects which variables to inherit from the harness.
    /// - `environment`: added after filtering, e.g. a token for one harness command.
    public static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    timeout: Duration = .seconds(1200), log keptLog: URL? = nil, appendToLog: Bool = false,
                    environmentPolicy: EnvironmentPolicy,
                    environment extra: [String: String] = [:], idleTimeout: Duration? = nil) async throws -> Result {
        try await run(executable, arguments, in: directory, timeout: timeout, log: keptLog,
                      timeZone: nil, environmentPolicy: environmentPolicy, environment: extra, logPreamble: "", appendToLog: appendToLog,
                      idleTimeout: idleTimeout, stallWatch: nil)
    }

    /// Runs a command and timestamps each persisted output line in the supplied time zone.
    public static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    timeout: Duration = .seconds(1200), log keptLog: URL? = nil,
                    timeZone: TimeZone,
                    environmentPolicy: EnvironmentPolicy,
                    environment extra: [String: String] = [:], logPreamble: String = "",
                    appendToLog: Bool = false, stallWatch: StallWatch? = nil) async throws -> Result {
        try await run(executable, arguments, in: directory, timeout: timeout, log: keptLog,
                      timeZone: Optional(timeZone), environmentPolicy: environmentPolicy, environment: extra, logPreamble: logPreamble,
                      appendToLog: appendToLog, idleTimeout: nil, stallWatch: stallWatch)
    }

    static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    timeout: Duration, deadline: ContinuousClock.Instant,
                    now: @Sendable () -> ContinuousClock.Instant, log: URL? = nil,
                    environmentPolicy: EnvironmentPolicy,
                    environment: [String: String] = [:]) async throws -> Result {
        try await run(executable, arguments, in: directory, timeout: timeout, log: log,
                      timeZone: .current, environmentPolicy: environmentPolicy, environment: environment,
                      logPreamble: "", appendToLog: log != nil,
                      idleTimeout: nil, stallWatch: nil, deadline: deadline, now: now)
    }

    private static func run(_ executable: String, _ arguments: [String], in directory: URL,
                    timeout: Duration, log keptLog: URL?, timeZone: TimeZone?,
                    environmentPolicy: EnvironmentPolicy,
                    environment extra: [String: String], logPreamble: String, appendToLog: Bool, idleTimeout: Duration?,
                    stallWatch: StallWatch?, deadline: ContinuousClock.Instant? = nil,
                    now: @Sendable () -> ContinuousClock.Instant = { .now }) async throws -> Result {
        try Task.checkCancellation()
        let logURL = keptLog ?? FileManager.default.temporaryDirectory.appending(path: "agentos-\(UUID().uuidString).log")
        if appendToLog {
            try AgentLog.appendChecked(Data(logPreamble.utf8), to: logURL)
        } else {
            FileManager.default.createFile(atPath: logURL.path, contents: Data(logPreamble.utf8))
        }
        let outputPipe = Pipe()
        let activity = OutputActivity(marker: stallWatch?.marker)
        let outputTask = Task {
            try await collectOutput(from: outputPipe.fileHandleForReading, in: logURL, timeZone: timeZone, activity: activity)
        }
        defer {
            outputTask.cancel()
            try? outputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            if keptLog == nil { try? FileManager.default.removeItem(at: logURL) }
        }

        let pid = try spawn(executable, arguments, in: directory, environmentPolicy: environmentPolicy, environment: extra,
                            output: outputPipe.fileHandleForWriting.fileDescriptor)
        var processError: (any Error)?
        do { try outputPipe.fileHandleForWriting.close() }
        catch { processError = error }

        let started = ContinuousClock.now
        var descendants: [OwnedProcess] = []
        var status: Int32 = 0
        var idleTimedOut = false
        var timedOut = false
        var stalledFor: Duration?
        var endedEarly = false
        while true {
            for child in processTree(below: pid) where !descendants.contains(child) { descendants.append(child) }
            // Observe exit without reaping yet: reserving the PID keeps its process group ours until cleanup.
            var exitInfo = siginfo_t()
            if waitid(P_PID, id_t(pid), &exitInfo, WEXITED | WNOHANG | WNOWAIT) == -1, errno != EINTR {
                processError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if exitInfo.si_pid == pid { break }
            idleTimedOut = if let idleTimeout { await activity.idleTime >= idleTimeout } else { false }
            timedOut = ContinuousClock.now - started >= timeout || deadline.map { now() >= $0 } == true
            if let stallWatch { stalledFor = await activity.stalled(limit: stallWatch.limit, outOfTime: timedOut) }
            if processError != nil || Task.isCancelled || timedOut || idleTimedOut || stalledFor != nil {
                endedEarly = true
                break
            }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { endedEarly = true; break }
        }
        let ownedPID = pid
        let ownedDescendants = descendants
        // Cleanup is intentionally uncancelled. Parents must stay alive long enough to reap their children.
        await Task {
            for child in ownedDescendants.reversed() {
                guard child.isAlive else { continue }
                kill(child.pid, SIGKILL)
                let deadline = ContinuousClock.now + .milliseconds(300)
                while child.isAlive, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            kill(-ownedPID, SIGKILL)
        }.value
        while true {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid { break }
            if reaped == -1, errno != EINTR {
                processError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                break
            }
            await Task { try? await Task.sleep(for: .milliseconds(10)) }.value
        }
        await Task {
            while kill(-ownedPID, 0) == 0 || ownedDescendants.contains(where: \.isAlive) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }.value
        let bytes = try await outputTask.value
        var output = String(decoding: bytes, as: UTF8.self)
        try Task.checkCancellation()
        if let processError { throw processError }
        if let stalledFor, let stallWatch {
            let diagnostic = "Stopped: no output for \(stalledFor) after \"\(stallWatch.marker)\""
            output += "\n\(diagnostic)\n"
            append(diagnostic, to: logURL, producedAt: .now, timeZone: timeZone)
        } else if endedEarly && !idleTimedOut {
            let diagnostic = "Timed out after \(timeout)"
            output += "\n\(diagnostic)\n"
            append(diagnostic, to: logURL, producedAt: .now, timeZone: timeZone)
        }
        let signal = status & 0x7f
        return Result(
            status: endedEarly ? SIGKILL : (signal == 0 ? (status >> 8) & 0xff : signal),
            output: output,
            outputBytes: bytes,
            crashSignal: endedEarly ? SIGKILL : (signal == 0 ? nil : signal),
            idleTimedOut: idleTimedOut,
            timedOut: timedOut,
            stalledFor: stalledFor
        )
    }

    static func spawn(_ executable: String, _ arguments: [String], in directory: URL,
                      environmentPolicy: EnvironmentPolicy,
                      environment: [String: String], output: Int32) throws -> pid_t {
        // A private process group also catches descendants whose immediate parent exits between polls.
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        try checkPOSIX(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try checkPOSIX(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checkPOSIX(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try checkPOSIX(posix_spawnattr_setpgroup(&attributes, 0))
        try checkPOSIX(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
        try checkPOSIX(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try checkPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try checkPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO))
        let argv = ([executable] + normalizedArguments(arguments, executable: executable)).map { strdup($0) } + [nil]
        let launchEnvironment = toolEnvironment(for: environmentPolicy, adding: environment)
        let envp = launchEnvironment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp { if let pointer { free(pointer) } }
        }
        var pid: pid_t = 0
        observeLaunch?(executable, arguments, environmentPolicy)
        let error = argv.withUnsafeBufferPointer { args in
            envp.withUnsafeBufferPointer { env in
                posix_spawn(&pid, executable, &actions, &attributes, args.baseAddress!, env.baseAddress!)
            }
        }
        try checkPOSIX(error)
        return pid
    }

    static var parentEnvironment: [String: String] { inheritedEnvironment ?? ProcessInfo.processInfo.environment }

    /// Tools run with a clean environment: when the app is started from Xcode, its DYLD_* and __XCODE_* variables
    /// point at the app's build products and would leak into `swift test` and `git`.
    static func toolEnvironment(for policy: EnvironmentPolicy, adding extra: [String: String] = [:]) -> [String: String] {
        let parent = parentEnvironment
        var environment = parent
            .filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("__XCODE") && !$0.key.hasPrefix("__XPC_DYLD") }
        if case .agent(let allowlist) = policy {
            environment = environment.filter { EnvironmentAllowlist.matchesAny(allowlist, $0.key) }
        }
        // Keep tool lookup working even when PATH is not allowlisted.
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (parent["PATH"] ?? "")
        environment.merge(extra) { $1 }
        return environment
    }

    static func checkPOSIX(_ result: Int32) throws {
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }

    struct OwnedProcess: Sendable, Equatable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        init?(_ pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            self.pid = pid
            startSeconds = info.pbi_start_tvsec
            startMicroseconds = info.pbi_start_tvusec
        }

        var isAlive: Bool { Self(pid) == self }
    }

    static func processTree(below parent: pid_t) -> [OwnedProcess] {
        // proc_listchildpids counts pids, not bytes. Unused slots stay 0 and are filtered out.
        let estimate = proc_listchildpids(parent, nil, 0)
        guard estimate > 0 else { return [] }
        var children = [pid_t](repeating: 0, count: Int(estimate) + 32)
        let filled = children.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        let direct = children.prefix(Int(filled)).filter { $0 > 1 }
        return direct.compactMap(OwnedProcess.init) + direct.flatMap { processTree(below: $0) }
    }

    private actor OutputActivity {
        var stall: StallState?
        var lastOutput = ContinuousClock.now
        init(marker: String?) { stall = marker.map(StallState.init) }
        /// One call per chunk, so a check never sees the chunk's marker line without the lines after it.
        func producedOutput(endingLines lines: [String], partialLine: String) {
            lastOutput = .now
            stall?.observe(endedLines: lines, partialLine: partialLine)
        }
        var idleTime: Duration { ContinuousClock.now - lastOutput }
        /// How long it has been quiet after the marker, once that counts as stalled.
        func stalled(limit: Duration, outOfTime: Bool) -> Duration? {
            let idle = idleTime
            return stall?.hasStalled(quietFor: idle, limit: limit, outOfTime: outOfTime) == true ? idle : nil
        }
    }

    private static func collectOutput(from handle: FileHandle, in log: URL,
                                      timeZone: TimeZone?, activity: OutputActivity) async throws -> Data {
        var output = Data()
        var line = Data()
        var lastProducedAt = Date.now
        for await chunk in chunks(from: handle) {
            output.append(chunk.data)
            lastProducedAt = chunk.producedAt
            var ended: [String] = []
            for byte in chunk.data {
                if byte == 0x0A {
                    let text = String(decoding: line, as: UTF8.self)
                    ended.append(text)
                    append(text, to: log, producedAt: chunk.producedAt, timeZone: timeZone)
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
            await activity.producedOutput(endingLines: ended, partialLine: String(decoding: line, as: UTF8.self))
        }
        if !line.isEmpty {
            append(
                String(decoding: line, as: UTF8.self),
                to: log,
                producedAt: lastProducedAt,
                timeZone: timeZone
            )
        }
        return output
    }

    private struct OutputChunk: Sendable {
        let data: Data
        let producedAt: Date
    }

    private static func chunks(from handle: FileHandle) -> AsyncStream<OutputChunk> {
        AsyncStream { continuation in
            handle.readabilityHandler = { readableHandle in
                let data = readableHandle.availableData
                guard !data.isEmpty else {
                    readableHandle.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                continuation.yield(OutputChunk(data: data, producedAt: .now))
            }
            continuation.onTermination = { @Sendable _ in
                handle.readabilityHandler = nil
            }
        }
    }

    private static func append(_ line: String, to log: URL, producedAt: Date,
                               timeZone: TimeZone?) {
        if let timeZone {
            AgentLog.append(line, to: log, producedAt: producedAt, timeZone: timeZone)
        } else {
            AgentLog.append(line, to: log)
        }
    }

    private static func normalizedArguments(_ arguments: [String], executable: String) -> [String] {
        guard executable == "/usr/bin/env",
              arguments.first == "git",
              let command = arguments.firstIndex(of: "cherry-pick"),
              arguments.indices.contains(command + 1),
              arguments[command + 1] == "-q"
        else {
            return arguments
        }
        var result = arguments
        result.remove(at: command + 1)
        return result
    }
}
