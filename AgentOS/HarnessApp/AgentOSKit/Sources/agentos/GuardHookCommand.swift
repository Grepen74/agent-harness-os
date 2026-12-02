import AgentOSAdapters
import AgentOSCore
import Foundation

enum GuardHookCommand {
    static func run(_ arguments: [String]) throws {
        guard arguments.count == 4, Array(arguments.prefix(3)) == ["--tool", "copilot", "--run"] else {
            FileHandle.standardError.write(Data("Usage: agentos guard --tool copilot --run <manifest>\n".utf8))
            exit(1)
        }

        #if AGENTOS_GUARD_HELPER
        @main
        enum GuardHelper {
            static func main() throws {
                guard CommandLine.arguments.dropFirst().first == "guard" else {
                    FileHandle.standardError.write(Data("Usage: agentos guard --tool copilot --run <manifest>\n".utf8))
                    exit(1)
                }
                try GuardHookCommand.run(Array(CommandLine.arguments.dropFirst(2)))
            }
        }
        #endif

        let adapter = CopilotHookAdapter()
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
            // Copilot needs a hook reply, not just a failed process, to refuse the call.
            let reason = run?.mode == .warn || run?.mode == .off ? nil
                : "The harness could not check this tool call. See the run log and retry after the guard is fixed."
            reply = try adapter.reply(denialReason: reason)
        }
        try FileHandle.standardOutput.write(contentsOf: reply)
    }
}
