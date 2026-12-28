import AgentOSCore
import AppKit
import Darwin
import Foundation
import Observation

@MainActor @Observable
public final class RepositoryTerminalSession: RepositoryTerminal, TerminalSessionDriving {
    private let repository: URL
    private let environment: [String: String]
    @ObservationIgnored private let storageDirectory: URL
    @ObservationIgnored private lazy var restore = TerminalRestoreController(
        repository: repository, launchStore: TerminalAgentLaunchStore(directory: storageDirectory), terminal: self)
    @ObservationIgnored private let agentMonitor: TerminalAgentProcessMonitor
    @ObservationIgnored private var restoredAgentExit: (@MainActor () -> Void)?
    @ObservationIgnored private var child: TerminalChild?
    @ObservationIgnored private var reader: (any DispatchSourceRead)?
    @ObservationIgnored private var agentSampling: Task<Void, Never>?
    @ObservationIgnored private var agentMonitorError: String?
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var transcript = TerminalTranscript()
    @ObservationIgnored private var output: [UInt8] = []
    @ObservationIgnored private var outputReceiver: (@MainActor ([UInt8]) -> Void)?
    @ObservationIgnored private var windowSize = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    private var started = false
    private var closed = false
    public private(set) var displayedText = ""

    public init(repository: URL, environment: [String: String], storageDirectory: URL? = nil) {
        self.repository = repository
        self.environment = environment
        let repositoryPath = repository.resolvingSymlinksInPath().standardizedFileURL.path
        let terminalStorage = RepositoryStorage.root.appending(path: "terminal-launches", directoryHint: .isDirectory)
        self.storageDirectory = storageDirectory
            ?? RepositoryStorage.directory(for: Hashing.sha256(repositoryPath), in: terminalStorage)
        agentMonitor = TerminalAgentProcessMonitor(storageDirectory: self.storageDirectory)
    }

    public func start() throws {
        guard !closed, !started else { return }
        do {
            try restore.setTerminalSelected(true)
        } catch {
            guard started else { throw error }
            let message = "Could not restore the saved terminal agent: \(error.localizedDescription)"
            NSLog("%@", message)
            show(notice: message)
        }
    }

    public func attachOutput(_ receive: @escaping @MainActor ([UInt8]) -> Void) {
        outputReceiver = receive
        if !output.isEmpty { receive(output) }
    }

    public func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        let size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0, ws_ypixel: 0)
        guard size.ws_row != windowSize.ws_row || size.ws_col != windowSize.ws_col else { return }
        windowSize = size
        guard let child else { return }
        // The kernel sends SIGWINCH to the foreground job, so full-screen programs redraw at the new size.
        if ioctl(child.master, TIOCSWINSZ, &windowSize) == -1 {
            NSLog("Could not resize the repository terminal: %@", TerminalChild.lastError().localizedDescription)
        }
    }

    public func openShell(in directory: URL) throws {
        guard !closed else { throw POSIXError(.ENOTCONN) }
        guard !started else { return }
        let process = try TerminalChild.launch(in: directory, environment: environment, size: windowSize)
        child = process
        started = true
        let source = DispatchSource.makeReadSource(fileDescriptor: process.master, queue: .global(qos: .userInitiated))
        source.setEventHandler { @Sendable [weak self, weak source] in
            guard let source else { return }
            // Keep only one main-actor read pending while the PTY remains readable.
            source.suspend()
            Task(priority: .userInitiated) { @MainActor in
                defer { source.resume() }
                self?.readOutput()
            }
        }
        // Keep the descriptor valid until Dispatch has unregistered it.
        source.setCancelHandler { @Sendable in Darwin.close(process.master) }
        reader = source
        source.resume()
        agentSampling = Task { [weak self] in
            // Drain any startup output already waiting before relying on the read notification.
            self?.readOutput()
            while !Task.isCancelled {
                self?.observeAgentProcesses()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    public func runAgent(_ argv: [String], onExit: @escaping @MainActor () -> Void) throws {
        guard !argv.isEmpty, argv.allSatisfy({
            $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }) else { throw POSIXError(.EINVAL) }
        guard restoredAgentExit == nil else { throw POSIXError(.EBUSY) }
        let marker = UUID().uuidString
        let fish = environment["SHELL"].map { URL(filePath: $0).lastPathComponent == "fish" } ?? false
        let command = argv.map { argument in
            if fish {
                return "'" + argument.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "'", with: "\\'") + "'"
            }
            return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
        // Let the shell report completion even if the process exits between monitor samples.
        try send("command \(command); command printf '\\033]AgentOS=\(marker)\\007'\r")
        transcript.expectedAgentExit = Array("AgentOS=\(marker)".utf8)
        restoredAgentExit = onExit
    }

    public func send(_ text: String) throws {
        try send(bytes: Array(text.utf8))
    }

    public func send(bytes input: [UInt8]) throws {
        guard let child else { throw POSIXError(.ENOTCONN) }
        try input.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(child.master, base + offset, bytes.count - offset)
                if count > 0 { offset += count }
                else if count == 0 { throw POSIXError(.EIO) }
                else if errno != EINTR { throw TerminalChild.lastError() }
            }
        }
    }

    public func paste() throws {
        try pasteHandler.paste(from: .general)
    }

    public func drop(fileURLs: [URL]) throws {
        try pasteHandler.drop(fileURLs: fileURLs)
    }

    private var pasteHandler: TerminalPasteHandler {
        TerminalPasteHandler(sending: sendPasted, repository: repository)
    }

    /// Marks pasted input when the running program asked for bracketed paste, so it isn't taken as typed keys.
    private func sendPasted(_ text: String) throws {
        guard transcript.bracketedPaste else { return try send(text) }
        try send("\u{1B}[200~" + text.replacingOccurrences(of: "\u{1B}", with: "") + "\u{1B}[201~")
    }

    /// Shows a harness message in the terminal, on a line of its own.
    private func show(notice: String) {
        let bytes = Array("\r\n[\(notice)]\r\n".utf8)
        transcript.append(bytes[...])
        displayedText = transcript.text
        record(bytes)
    }

    private func record(_ bytes: [UInt8]) {
        output.append(contentsOf: bytes)
        if output.count > Self.retainedOutput * 2 {
            // Replay from a line start, so the emulator doesn't begin inside an escape sequence.
            var start = output.count - Self.retainedOutput
            if let newline = output[start...].firstIndex(of: 0x0A) { start = newline + 1 }
            output.removeFirst(start)
        }
        outputReceiver?(bytes)
    }

    private static let retainedOutput = 1 << 20

    public func close() {
        closed = true
        stopReading()
    }

    public func closeAndWait() async {
        close()
        await cleanup?.value
    }

    private func readOutput() {
        guard let child else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = Darwin.read(child.master, &buffer, buffer.count)
        if count > 0 {
            let exited = transcript.append(buffer.prefix(count))
            displayedText = transcript.text
            record(Array(buffer.prefix(count)))
            if exited {
                updateAgentLaunch { try agentMonitor.clearExitedAgent() }
                let onExit = restoredAgentExit
                restoredAgentExit = nil
                onExit?()
            }
        } else if count == 0 || errno == EIO {
            show(notice: "Shell exited.")
            updateAgentLaunch { try agentMonitor.clearExitedAgent() }
            stopReading()
        } else if errno != EAGAIN && errno != EINTR {
            show(notice: "Could not read the shell: \(TerminalChild.lastError().localizedDescription)")
            stopReading()
        }
    }

    private func observeAgentProcesses() {
        guard let child else { return }
        updateAgentLaunch { try agentMonitor.sample(shell: child.pid, master: child.master) }
    }

    private func updateAgentLaunch(_ update: () throws -> Void) {
        do {
            try update()
            agentMonitorError = nil
        } catch {
            let message = error.localizedDescription
            if message != agentMonitorError {
                NSLog("Could not update the terminal's saved agent launch: %@", message)
                agentMonitorError = message
            }
        }
    }

    private func stopReading() {
        restoredAgentExit = nil
        transcript.expectedAgentExit = nil
        agentSampling?.cancel()
        agentSampling = nil
        agentMonitor.terminalWillClose()
        if let child {
            cleanup = child.terminate()
            self.child = nil
        }
        reader?.cancel()
        reader = nil
    }

    isolated deinit { stopReading() }
}

private struct TerminalChild: Sendable {
    let pid: pid_t
    let master: Int32

    static func launch(in repository: URL, environment: [String: String], size: winsize) throws -> Self {
        var environment = environment
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // The Terminal tab emulates xterm, whatever terminal (if any) launched the app.
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = nil
        environment["TERM_PROGRAM_VERSION"] = nil
        if environment["LANG"] == nil, environment["LC_ALL"] == nil, environment["LC_CTYPE"] == nil {
            // Apps opened from Finder get no locale, which makes shells mangle non-ASCII text.
            environment["LANG"] = "en_US.UTF-8"
        }
        environment["PWD"] = repository.path
        let arguments = [shell, "-il"]
        let variables = environment.map { "\($0.key)=\($0.value)" }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = variables.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }

        // The pipe reports pre-exec errors; on successful exec its write end closes automatically.
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { throw lastError() }
        let readEnd = pipeFDs[0], writeEnd = pipeFDs[1]
        defer { Darwin.close(readEnd) }
        guard fcntl(writeEnd, F_SETFD, FD_CLOEXEC) != -1, fcntl(readEnd, F_SETFD, FD_CLOEXEC) != -1 else {
            let error = lastError()
            Darwin.close(writeEnd)
            throw error
        }
        var master: Int32 = -1
        var size = size
        let pid = repository.path.withCString { path in
            shell.withCString { executable in
                argv.withUnsafeBufferPointer { args in
                    envp.withUnsafeBufferPointer { env in
                        let args = args.baseAddress!, env = env.baseAddress!
                        let pid = forkpty(&master, nil, nil, &size)
                        if pid == 0 {
                            // Only async-signal-safe calls between fork and exec.
                            Darwin.close(readEnd)
                            if chdir(path) == 0 { execve(executable, args, env) }
                            var failure = errno
                            _ = Darwin.write(writeEnd, &failure, MemoryLayout<Int32>.size)
                            _exit(127)
                        }
                        return pid
                    }
                }
            }
        }
        let launchError = errno
        Darwin.close(writeEnd)
        guard pid > 0 else { throw error(launchError) }
        let child = Self(pid: pid, master: master)
        var failure: Int32 = 0
        var count: Int
        repeat { count = Darwin.read(readEnd, &failure, MemoryLayout<Int32>.size) } while count < 0 && errno == EINTR
        guard count == 0, fcntl(master, F_SETFD, FD_CLOEXEC) != -1, fcntl(master, F_SETFL, O_NONBLOCK) != -1 else {
            let error = count > 0 ? Self.error(failure) : lastError()
            Darwin.close(master)
            _ = child.terminate()
            throw error
        }
        return child
    }

    func terminate() -> Task<Void, Never> {
        // Shell job control puts background and foreground jobs in their own process groups.
        let descendants = ProcessRunner.processTree(below: pid)
        return Task.detached {
            for child in descendants.reversed() where child.isAlive {
                kill(child.pid, SIGKILL)
                let deadline = ContinuousClock.now + .milliseconds(300)
                while child.isAlive && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            kill(pid, SIGKILL)
            while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
        }
    }

    static func lastError() -> POSIXError { error(errno) }

    private static func error(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
