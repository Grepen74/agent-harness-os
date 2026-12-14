import AgentOSCore
import Foundation

public struct CopilotGuardConfiguration: Sendable {
    public let mode: AgentGuardMode
    public let storage: URL
    public let command: URL

    public init(mode: AgentGuardMode, storage: URL, command: URL) {
        self.mode = mode
        self.storage = storage
        self.command = command
    }
}

public struct CopilotHookAdapter: AgentToolHookAdapter {
    public init() {}

    public func toolCall(from input: Data) throws -> AgentToolCall {
        let request = try JSONDecoder().decode(Request.self, from: input)
        let args = request.toolArgs
        let paths = [args?.path, args?.file_path].compactMap { $0 }
        switch request.toolName {
        case "view", "read", "glob", "grep": return AgentToolCall(kind: .read, paths: paths)
        case "bash", "powershell", "shell":
            guard let command = args?.command else { throw AgentFailure("Copilot's shell hook call has no command.") }
            return AgentToolCall(kind: .shell, command: command)
        case "edit", "write", "replace", "multiedit", "str_replace_editor":
            return try mutation(.write, paths: paths)
        case "create": return try mutation(.create, paths: paths)
        case "delete": return try mutation(.delete, paths: paths)
        case "move": return try mutation(.move, paths: paths + [args?.destination].compactMap { $0 })
        case "apply_patch":
            let patchPaths = (args?.patch ?? args?.input ?? "").split(whereSeparator: \.isNewline).compactMap { line in
                ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "].first {
                    line.hasPrefix($0)
                }.map { String(line.dropFirst($0.count)) }
            }
            return try mutation(.write, paths: patchPaths)
        default: return AgentToolCall(kind: .other)
        }
    }

    public func reply(denialReason: String?) throws -> Data {
        try JSONEncoder().encode(Reply(permissionDecision: denialReason == nil ? nil : "deny",
                                       permissionDecisionReason: denialReason))
    }

    private func mutation(_ kind: AgentToolCall.Kind, paths: [String]) throws -> AgentToolCall {
        guard !paths.isEmpty else { throw AgentFailure("Copilot's \(kind.rawValue) hook call has no target path.") }
        return AgentToolCall(kind: kind, paths: paths)
    }

    private struct Request: Decodable {
        let toolName: String
        let toolArgs: Arguments?

        private enum CodingKeys: String, CodingKey { case toolName, toolArgs }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            toolName = try fields.decode(String.self, forKey: .toolName)
            switch toolName {
            case "view", "read", "glob", "grep", "bash", "powershell", "shell", "edit", "write", "replace",
                 "multiedit", "str_replace_editor", "create", "delete", "move", "apply_patch":
                if let string = try? fields.decode(String.self, forKey: .toolArgs) {
                    if toolName == "apply_patch",
                       string.split(maxSplits: 1, whereSeparator: \.isNewline).first == "*** Begin Patch" {
                        toolArgs = Arguments(patch: string)
                    } else {
                        toolArgs = try JSONDecoder().decode(Arguments.self, from: Data(string.utf8))
                    }
                } else {
                    toolArgs = try fields.decodeIfPresent(Arguments.self, forKey: .toolArgs)
                }
            default: toolArgs = nil
            }
        }
    }

    private struct Arguments: Decodable {
        var path: String?
        var file_path: String?
        var destination: String?
        var command: String?
        var patch: String?
        var input: String?
    }

    private struct Reply: Encodable {
        let permissionDecision: String?
        let permissionDecisionReason: String?
    }
}

extension CopilotHookAdapter {
    struct Launch {
        let arguments: [String]
        let run: AgentGuardRun
    }

    func configure(_ configuration: CopilotGuardConfiguration, id: RunID, role: AgentRole, scope: AgentWriteScope,
                   log: URL?) throws -> Launch {
        let directory = configuration.storage.appending(path: "agent-guards/\(UUID().uuidString)", directoryHint: .isDirectory)
        let plugin = directory.appending(path: "plugin", directoryHint: .isDirectory)
        let hooks = plugin.appending(path: "hooks", directoryHint: .isDirectory)
        let manifest = directory.appending(path: "run.json")
        let run = AgentGuardRun(id: id, role: role, mode: configuration.mode, scope: scope,
                                liveLog: log ?? directory.appending(path: "live.log"),
                                hitRecord: directory.appending(path: "hits.jsonl"))
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: hooks, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        try encoder.encode(run).write(to: manifest, options: .atomic)
        try encoder.encode(["name": "agentos-guard", "version": "1.0.0"])
            .write(to: plugin.appending(path: "plugin.json"), options: .atomic)
        let command = "\(Self.quote(configuration.command.path)) guard --tool copilot --run \(Self.quote(manifest.path))"
        let hook = ["type": "command", "bash": command]
        let config = HookConfiguration(version: 1, hooks: ["preToolUse": [hook]])
        try encoder.encode(config).write(to: hooks.appending(path: "hooks.json"), options: .atomic)
        return Launch(arguments: ["--plugin-dir", plugin.path], run: run)
    }

    private struct HookConfiguration: Encodable {
        let version: Int
        let hooks: [String: [[String: String]]]
    }

    private static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
