import AgentOSAdapters
import AgentOSCore
import Foundation

enum GuardHookCommand {
    static let usage = "Usage: agentos guard --tool <copilot|claude-code> --run <manifest>\n"

    static func run(_ arguments: [String]) throws {
        guard arguments.count == 4, arguments[0] == "--tool", arguments[2] == "--run" else {
            FileHandle.standardError.write(Data(usage.utf8))
            exit(1)
        }
        let adapter: any AgentToolHookAdapter
        switch arguments[1] {
        case "copilot": adapter = CopilotHookAdapter()
        case "claude-code": adapter = ClaudeCodeHookAdapter()
        default:
            FileHandle.standardError.write(Data(usage.utf8))
            exit(1)
        }

        var run: AgentGuardRun?
        let reply: Data
        do {
            let manifest = try Data(contentsOf: URL(filePath: arguments[3]))
            let decoded = try JSONDecoder().decode(AgentGuardRun.self, from: manifest)
            run = decoded
            let input = try FileHandle.standardInput.readToEnd() ?? Data()
            reply = try AgentGuardCommand.respond(to: input, using: adapter, run: decoded)
        } catch {
            let message = "agentos guard: could not evaluate or record the tool call: \(error)"
            AgentLog.append(message, to: run?.liveLog)
            FileHandle.standardError.write(Data((message + "\n").utf8))
            // Return a hook reply so the runtime refuses the call even when evaluation failed.
            let reason = run?.mode == .warn || run?.mode == .off ? nil
                : "The harness could not check this tool call. See the run log and retry after the guard is fixed."
            reply = try adapter.reply(denialReason: reason)
        }
        try FileHandle.standardOutput.write(contentsOf: reply)
    }
}

#if AGENTOS_GUARD_HELPER
@main
enum GuardHelper {
    static func main() throws {
        guard CommandLine.arguments.dropFirst().first == "guard" else {
            FileHandle.standardError.write(Data(GuardHookCommand.usage.utf8))
            exit(1)
        }
        try GuardHookCommand.run(Array(CommandLine.arguments.dropFirst(2)))
    }
}
#endif
