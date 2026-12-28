import Foundation

public enum TerminalAgentLaunch: Sendable, Equatable, Codable {
    case claude
    case copilot(sessionID: String)
    case claudeSession(sessionID: String)
    case copilotContinue

    public var executable: String {
        switch self {
        case .claude, .claudeSession: "claude"
        case .copilot, .copilotContinue: "copilot"
        }
    }

    public var arguments: [String] {
        switch self {
        case .claude, .copilotContinue: ["--continue"]
        case let .claudeSession(id), let .copilot(id): ["--resume", id]
        }
    }

    // Keep reading the executable-and-arguments records written before auto-restore.
    private struct Command: Codable {
        let executable: String
        let arguments: [String]
    }

    public init(from decoder: any Decoder) throws {
        let command = try Command(from: decoder)
        switch (command.executable, command.arguments) {
        case ("claude", ["--continue"]): self = .claude
        case ("copilot", ["--continue"]): self = .copilotContinue
        case ("claude", let args) where args.count == 2 && args[0] == "--resume":
            self = .claudeSession(sessionID: args[1])
        case ("copilot", let args) where args.count == 2 && args[0] == "--resume":
            self = .copilot(sessionID: args[1])
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Invalid saved terminal agent command."))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        try Command(executable: executable, arguments: arguments).encode(to: encoder)
    }

    static func toolName(for executable: String) -> String? {
        let name = executable.split(separator: "/").last.map(String.init)
        return name == "claude" || name == "copilot" ? name : nil
    }

    init(tool: String, arguments: [String]) {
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
                self = tool == "claude" ? .claudeSession(sessionID: id) : .copilot(sessionID: id)
                return
            }
        }
        self = tool == "claude" ? .claude : .copilotContinue
    }
}

public struct TerminalAgentLaunchStore: Sendable {
    struct Record: Codable {
        let id: UUID
        let launch: TerminalAgentLaunch
    }

    private let directory: URL
    private var recordURL: URL { directory.appending(path: "terminal-agent-launch.json") }

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ launch: TerminalAgentLaunch) throws {
        try save(Record(id: UUID(), launch: launch))
    }

    public func load() throws -> TerminalAgentLaunch? {
        try readRecord()?.launch
    }

    func save(_ record: Record) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
    }

    func readRecord() throws -> Record? {
        do {
            return try JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func clear(id: UUID) throws {
        // Another terminal may have replaced this repository's saved launch.
        guard try readRecord()?.id == id else { return }
        do {
            try FileManager.default.removeItem(at: recordURL)
        } catch CocoaError.fileNoSuchFile {
            // The record is already cleared.
        }
    }
}
