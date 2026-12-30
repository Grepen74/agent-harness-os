import AgentOSCore
import Foundation

public struct ClaudeCodeHookAdapter: AgentToolHookAdapter {
    public init() {}

    public func toolCall(from input: Data) throws -> AgentToolCall {
        let request = try JSONDecoder().decode(Request.self, from: input)
        return request.call
    }

    public func reply(denialReason: String?) throws -> Data {
        try JSONEncoder().encode(Reply(hookSpecificOutput: denialReason.map {
            Reply.Output(permissionDecisionReason: $0)
        }))
    }

    private struct Request: Decodable {
        let call: AgentToolCall

        private enum Keys: String, CodingKey {
            case tool = "tool_name", input = "tool_input"
            case command, filePath = "file_path", notebookPath = "notebook_path"
        }

        init(from decoder: any Decoder) throws {
            let request = try decoder.container(keyedBy: Keys.self)
            let tool = try request.decode(String.self, forKey: .tool)
            switch tool {
            case "Bash", "Write", "Edit", "MultiEdit", "NotebookEdit", "Read":
                let args = try request.nestedContainer(keyedBy: Keys.self, forKey: .input)
                if tool == "Bash" {
                    call = try AgentToolCall(kind: .shell, command: args.decode(String.self, forKey: .command))
                } else {
                    let path = try args.decode(String.self, forKey: tool == "NotebookEdit" ? .notebookPath : .filePath)
                    call = AgentToolCall(kind: tool == "Read" ? .read : .write, paths: [path])
                }
            default:
                call = AgentToolCall(kind: .other)
            }
        }
    }

    private struct Reply: Encodable {
        let hookSpecificOutput: Output?

        struct Output: Encodable {
            let hookEventName = "PreToolUse"
            let permissionDecision = "deny"
            let permissionDecisionReason: String
        }
    }
}

extension ClaudeCodeHookAdapter {
    struct Launch {
        let settings: URL
        let run: AgentGuardRun
    }

    func configure(storage: URL, command: URL, request: AgentRuntimeRequest) throws -> Launch {
        let rules = request.guardRules
        let (run, manifest) = try AgentGuardRun.prepare(in: storage, id: request.runID ?? UUID().uuidString,
                                                       role: rules.role, mode: rules.mode, scope: rules.scope,
                                                       log: request.log)
        let settings = manifest.deletingLastPathComponent().appending(path: "settings.json")
        let hook = ["type": "command",
                    "command": AgentGuardCommand.shellCommand(executable: command, tool: "claude-code", manifest: manifest)]
        // An omitted matcher runs the guard for every tool, including future tools the adapter treats as .other.
        let configuration = ["hooks": ["PreToolUse": [["hooks": [hook]]]]]
        try JSONEncoder().encode(configuration).write(to: settings, options: .atomic)
        return Launch(settings: settings, run: run)
    }
}
