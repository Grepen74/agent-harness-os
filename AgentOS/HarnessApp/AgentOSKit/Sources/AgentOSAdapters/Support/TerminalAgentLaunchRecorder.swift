import Foundation

public struct TerminalAgentLaunch: Codable, Sendable {
    public let executable: String
    public let arguments: [String]

    static func toolName(for executable: String) -> String? {
        let name = executable.split(separator: "/").last.map(String.init)
        return name == "claude" || name == "copilot" ? name : nil
    }

    fileprivate init(executable: String, arguments: [String]) {
        self.executable = executable
        let options = arguments.prefix { $0 != "--" }
        for (index, option) in options.enumerated() {
            let id: String
            if option == "--resume", index + 1 < options.count {
                id = options[index + 1]
            } else if option.hasPrefix("--resume=") {
                id = String(option.dropFirst("--resume=".count))
            } else {
                continue
            }
            if !id.isEmpty, !id.hasPrefix("-") {
                self.arguments = ["--resume", id]
                return
            }
        }
        self.arguments = ["--continue"]
    }
}

/// Receives lifecycle events from one terminal, in order, and persists its resumable launch.
public final class TerminalAgentLaunchRecorder {
    private struct Record: Codable {
        let id: UUID
        let launch: TerminalAgentLaunch
    }

    private let storageDirectory: URL
    private var recordURL: URL { storageDirectory.appending(path: "terminal-agent-launch.json") }
    private var active: (pid: Int32, id: UUID)?
    private var closing = false

    public init(storageDirectory: URL) {
        self.storageDirectory = storageDirectory
    }

    public func savedLaunch() throws -> TerminalAgentLaunch? {
        try readRecord()?.launch
    }

    public func processStarted(pid: Int32, executable: String, arguments: [String], isForeground: Bool) throws {
        guard !closing, isForeground, let tool = TerminalAgentLaunch.toolName(for: executable) else { return }
        let record = Record(id: UUID(), launch: TerminalAgentLaunch(executable: tool, arguments: arguments))
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        active = (pid, record.id)
    }

    public func processExited(pid: Int32) throws {
        guard !closing, let active, active.pid == pid else { return }
        // A newer terminal may have replaced this repository's saved launch.
        if try readRecord()?.id == active.id {
            do {
                try FileManager.default.removeItem(at: recordURL)
            } catch CocoaError.fileNoSuchFile {
                // The record is already cleared.
            }
        }
        self.active = nil
    }

    public func terminalWillClose() {
        closing = true
    }

    private func readRecord() throws -> Record? {
        do {
            return try JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}
