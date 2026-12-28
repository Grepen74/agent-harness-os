import Darwin
import Foundation

/// Observes the shell's foreground job without interpreting terminal input or shell syntax.
@MainActor
final class TerminalAgentProcessMonitor {
    private let recorder: TerminalAgentLaunchRecorder
    private var active: (process: ProcessRunner.OwnedProcess, group: pid_t)?

    init(storageDirectory: URL) {
        recorder = TerminalAgentLaunchRecorder(storageDirectory: storageDirectory)
    }

    func sample(shell: pid_t, master: Int32) throws {
        try clearExitedAgent()
        let group = tcgetpgrp(master)
        guard group > 1, group != shell, group != active?.group else { return }
        for process in ProcessRunner.processTree(below: shell) where getpgid(process.pid) == group {
            guard let (tool, arguments) = Self.agentCommand(pid: process.pid),
                  process.isAlive, tcgetpgrp(master) == group else { continue }
            try recorder.processStarted(pid: process.pid, executable: tool, arguments: arguments, isForeground: true)
            active = (process, group)
            return
        }
    }

    func clearExitedAgent() throws {
        if let active, !active.process.isAlive {
            try recorder.processExited(pid: active.process.pid)
            self.active = nil
        }
    }

    func terminalWillClose() {
        recorder.terminalWillClose()
    }

    private static let argumentBufferSize: Int = {
        var maximum: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &maximum, &size, nil, 0) == 0, maximum > 0 else { return Int(ARG_MAX) }
        return Int(maximum)
    }()

    private static func agentCommand(pid: pid_t) -> (String, [String])? {
        var bytes = [UInt8](repeating: 0, count: argumentBufferSize)
        var size = bytes.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let result = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        let headerSize = MemoryLayout<Int32>.size
        guard result == 0, size > headerSize else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0, let pathEnd = bytes[headerSize..<size].firstIndex(of: 0),
              let argumentsStart = bytes[pathEnd..<size].firstIndex(where: { $0 != 0 }) else { return nil }

        // KERN_PROCARGS2 gives argc, the exec path, NUL padding, argv, then environment strings.
        let executable = String(decoding: bytes[headerSize..<pathEnd], as: UTF8.self)
        let argv = bytes[argumentsStart..<size].split(separator: 0, maxSplits: count,
                                                       omittingEmptySubsequences: false)
            .prefix(count).map { String(decoding: $0, as: UTF8.self) }
        guard let invokedAs = argv.first, argv.count == count else { return nil }
        if let tool = TerminalAgentLaunch.toolName(for: executable) ?? TerminalAgentLaunch.toolName(for: invokedAs) {
            return (tool, Array(argv.dropFirst()))
        }

        // Script installations run under an interpreter, with the script path as its first operand.
        let interpreter = invokedAs.split(separator: "/").last
        if ["node", "bash", "sh", "zsh", "bun"].contains(where: { $0 == interpreter }),
           argv.count > 1, !argv[1].hasPrefix("-"), let tool = TerminalAgentLaunch.toolName(for: argv[1]) {
            return (tool, Array(argv.dropFirst(2)))
        }
        return nil
    }
}
