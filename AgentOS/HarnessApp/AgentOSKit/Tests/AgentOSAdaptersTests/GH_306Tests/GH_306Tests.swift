// API: CopilotRuntime.run(_:) and ClaudeCodeRuntime.run(_:) expose AgentRuntimeRequest.runID
// to the launched agent as AGENTOS_RUN. `agentos mcp` uses newline-delimited JSON-RPC over
// stdio; with AGENTOS_RUN set, initialize returns refusal instructions, tools/list returns
// an empty tools array, and tools/call returns a refusal explaining who cannot use it.
// Review-only criterion 3: the "MCP server" docs explain command matching, wrappers,
// and how environment propagation limits the AGENTOS_RUN check.

@testable import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_306Tests {
    enum Runtime: String, CaseIterable, Sendable {
        case copilot, claude
    }

    @Test(arguments: Runtime.allCases, [AgentGuardMode.off, .enforce])
    func agentProcessReceivesItsOwnRunID(_ kind: Runtime, guardMode: AgentGuardMode) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let executable = try fixture.makeAgent()
        let environment = fixture.environment.merging([
            "FIXTURE_RUNTIME": kind.rawValue,
            "AGENTOS_RUN": "inherited-not-this-run",
            "COPILOT_HOME": fixture.home.path,
            "CLAUDE_CONFIG_DIR": fixture.home.path,
        ]) { _, value in value }
        let runtime: any AgentRuntime = switch kind {
        case .copilot:
            AgentOSAdapters.CopilotRuntime(executable: executable.path, environment: environment,
                guardStorage: fixture.root, guardCommand: executable, now: { .now })
        case .claude:
            ClaudeCodeRuntime(executable: executable.path, environment: environment,
                guardStorage: fixture.root, guardCommand: executable, now: { .now })
        }

        let runID = "gh306-\(UUID().uuidString)"
        let scope = AgentWriteScope(directory: fixture.worktree, predictedPaths: [], testArea: "", testFolder: "",
                                    recordedTestFiles: [], testsLocked: false)
        let request = AgentRuntimeRequest(prompt: "Report the process's harness run marker.",
            workingDirectory: fixture.worktree, extraReadableDirectories: [], model: nil, fallbackModels: [],
            effort: nil, fallbackEfforts: [], deniedTools: [], protectedPaths: [],
            guardRules: AgentRuntimeGuardRules(mode: guardMode, role: .implementer, scope: scope),
            timeout: HangGuard.timeout, log: fixture.root.appending(path: "agent.log"), silent: true, runID: runID)
        let result = try await withHangGuard("\(kind.rawValue) environment probe finishes") {
            try await runtime.run(request)
        }
        try #require(result.outcome == .finished, "The scripted agent did not finish: \(result.output)")
        let prefix = "launch-probe AGENTOS_RUN="
        let marker = try #require(result.output.split(whereSeparator: \.isNewline).first { $0.hasPrefix(prefix) },
                                  "The run did not report the scripted agent's environment: \(result.output)")
        let actualRunID = String(marker.dropFirst(prefix.count))
        #expect(actualRunID == runID, "The agent process received AGENTOS_RUN=\(actualRunID), expected \(runID).")
    }

    @Test(arguments: ["gh306-wrapper-run"])
    func markedMCPServerInitializesButRefusesHarnessAgents(_ marker: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let process = try LineProcess.start(try Self.builtCLI().path, ["mcp"], in: fixture.worktree,
            environment: fixture.environment.merging(["AGENTOS_RUN": marker]) { _, value in value })
        do {
            try await withHangGuard("agentos mcp answers JSON-RPC requests while stdin is open") {
                var client = MCPClient(process)
                let initialized = try await client.call("initialize", id: 1, params: [
                    "protocolVersion": "2025-03-26",
                    "capabilities": [String: Any](),
                    "clientInfo": ["name": "GH-306 acceptance test", "version": "1"],
                ])
                let result = try #require(initialized["result"] as? [String: Any],
                                          "initialize must succeed even inside a harness run: \(initialized)")
                #expect((result["protocolVersion"] as? String)?.isEmpty == false)
                Self.expectRefusal(result["instructions"] as? String ?? "", in: "initialize instructions")
                try client.send(["jsonrpc": "2.0", "method": "notifications/initialized"])

                let listed = try await client.call("tools/list", id: 2)
                let list = try #require(listed["result"] as? [String: Any],
                                        "A run-marked server must answer tools/list: \(listed)")
                let tools = try #require(list["tools"] as? [Any], "tools/list must return a tools array.")
                #expect(tools.isEmpty, "A run-marked server advertised tools: \(tools)")

                for (index, name) in ["list_work", "not_a_registered_tool"].enumerated() {
                    let reply = try await client.call("tools/call", id: 3 + index,
                                                      params: ["name": name, "arguments": [String: Any]()])
                    let error = reply["error"] as? [String: Any]
                    let toolResult = reply["result"] as? [String: Any]
                    let content = toolResult?["content"] as? [[String: Any]] ?? []
                    let text = error?["message"] as? String ?? content.compactMap { $0["text"] as? String }
                        .joined(separator: "\n")
                    Self.expectRefusal(text, in: "tools/call for \(name)")
                }
            }
        } catch {
            await process.stop(grace: .zero)
            throw error
        }
        await process.stop(grace: .zero)
    }

    private static func expectRefusal(_ text: String, in reply: String) {
        let normalized = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        #expect(normalized.range(of: #"\bharness\b"#, options: .regularExpression) != nil
            && normalized.range(of: #"\b(?:agents?|runs?)\b"#, options: .regularExpression) != nil,
            "\(reply) must explain that the refusal is for harness agents: \(text)")
        #expect(normalized.range(of: #"\b(?:not|no|only|can't|cannot|won't|doesn't|disabled|unavailable|denied|refus\w*)\b"#,
                                 options: .regularExpression) != nil,
            "\(reply) must say that service is not available to harness agents: \(text)")
    }

    private static func builtCLI() throws -> URL {
        let products = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [products.appending(path: "agentos"), package.appending(path: ".build/debug/agentos")]
        return try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
                            "The built agentos executable is required for the stdio acceptance test.")
    }

    private final class BundleMarker: NSObject {}

    private struct MCPClient {
        private let process: LineProcess
        private var lines: AsyncStream<String>.Iterator

        init(_ process: LineProcess) {
            self.process = process
            lines = process.lines.makeAsyncIterator()
        }

        func send(_ message: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: message)
            try process.send(String(decoding: data, as: UTF8.self))
        }

        mutating func call(_ method: String, id: Int, params: [String: Any] = [:]) async throws -> [String: Any] {
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            while let line = await lines.next() {
                let decoded = try? JSONSerialization.jsonObject(with: Data(line.utf8))
                let message = try #require(decoded as? [String: Any],
                    "agentos mcp did not answer \(method) with JSON-RPC; stdout said: \(line)")
                guard message["id"] as? Int == id else { continue }
                #expect(message["jsonrpc"] as? String == "2.0")
                return message
            }
            try Task.checkCancellation()
            throw MissingReply(method: method, stderr: process.errorOutput())
        }

        private struct MissingReply: Error, CustomStringConvertible {
            let method: String
            let stderr: String
            var description: String { "agentos mcp closed stdout without answering \(method). Stderr: \(stderr)" }
        }
    }

    private struct Fixture: Sendable {
        let root: URL
        var home: URL { root.appending(path: "isolated home") }
        var worktree: URL { root.appending(path: "agent working directory") }
        var environment: [String: String] {
            ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin", "TMPDIR": root.path]
        }

        init() throws {
            let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH306_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            root = scratch.resolvingSymlinksInPath().appending(path: "GH-306-\(UUID().uuidString)")
            for directory in [home, worktree] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func remove() {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not remove GH-306 fixture: \(error)") }
        }

        func makeAgent() throws -> URL {
            let executable = root.appending(path: "scripted-agent")
            try Data(Self.probe.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            return executable
        }

        private static let probe = #"""
            #!/bin/sh
            set -eu
            if [ "${1:-}" = --version ]; then
              case "$FIXTURE_RUNTIME" in
                copilot) printf '%s\n' 'GitHub Copilot CLI 1.0.117' ;;
                claude) printf '%s\n' '2.7.41 (Claude Code)' ;;
              esac
              exit 0
            fi
            marker="launch-probe AGENTOS_RUN=${AGENTOS_RUN-<unset>}"
            case "$FIXTURE_RUNTIME" in
              copilot) printf '%s\n' "$marker" ;;
              claude) printf '{"type":"result","subtype":"success","result":"%s"}\n' "$marker" ;;
            esac

            """#
    }
}
