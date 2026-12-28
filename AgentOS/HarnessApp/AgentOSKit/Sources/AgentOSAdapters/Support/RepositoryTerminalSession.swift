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
            transcript.append(Array("[\(message)]\n".utf8)[...])
            displayedText = transcript.text
        }
    }

    public func openShell(in directory: URL) throws {
        guard !closed else { throw POSIXError(.ENOTCONN) }
        guard !started else { return }
        let process = try TerminalChild.launch(in: directory, environment: environment)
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
        guard let child else { throw POSIXError(.ENOTCONN) }
        try Data(text.utf8).withUnsafeBytes { bytes in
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
        TerminalPasteHandler(sending: send, repository: repository)
    }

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
            if transcript.append(buffer.prefix(count)) {
                updateAgentLaunch { try agentMonitor.clearExitedAgent() }
                let onExit = restoredAgentExit
                restoredAgentExit = nil
                onExit?()
            }
            displayedText = transcript.text
        } else if count == 0 || errno == EIO {
            displayedText += "\n[Shell exited.]"
            updateAgentLaunch { try agentMonitor.clearExitedAgent() }
            stopReading()
        } else if errno != EAGAIN && errno != EINTR {
            displayedText += "\n[Could not read the shell: \(TerminalChild.lastError().localizedDescription)]"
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

    static func launch(in repository: URL, environment: [String: String]) throws -> Self {
        var environment = environment
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        environment["TERM"] = environment["TERM"] ?? "dumb"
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
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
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
