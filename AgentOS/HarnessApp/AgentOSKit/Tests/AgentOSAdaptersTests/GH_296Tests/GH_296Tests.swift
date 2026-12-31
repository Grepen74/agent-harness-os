// API: AgentOSCore.HarnessMCPPolicy.disabledServerNames(in:) selects names from ConfiguredMCPServer
// values. CopilotRuntime and ClaudeCodeRuntime apply that decision when launching a run.
// Review-only part of AC1 (parent AC11): both adapters use the shared selector and own only
// tool-specific config discovery and disabling.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_296Tests {
    @Test func sharedSelectionUsesExecutableAndSubcommandNotServerName() {
        let configured = [
            ConfiguredMCPServer(name: "status", command: "agentos", arguments: ["mcp"]),
            ConfiguredMCPServer(name: "work queue", command: "/Applications/Harness Tools/bin/agentos",
                                arguments: ["mcp", "/work/My Repo"]),
            ConfiguredMCPServer(name: "agentos", command: "notes-server", arguments: ["mcp"]),
            ConfiguredMCPServer(name: "lookalike", command: "/tools/not-agentos", arguments: ["mcp"]),
            ConfiguredMCPServer(name: "non-server", command: "agentos", arguments: ["work", "--ticket", "mcp"]),
            ConfiguredMCPServer(name: "no-subcommand", command: "agentos", arguments: []),
        ]

        #expect(HarnessMCPPolicy.disabledServerNames(in: configured) == ["status", "work queue"])
    }

    @Test func copilotDisablesEveryMatchingServerFromCopilotHomeOnly() async throws {
        let files = try Fixture()
        defer { files.remove() }
        try files.writeServers([
            "agentos": Server(command: "agentos", args: ["mcp"]),
            "harness-status": Server(command: "/tools with spaces/agentos", args: ["mcp", "/repo"]),
            "notes": Server(command: "notes-server", args: ["mcp"]),
            "harness-command": Server(command: "agentos", args: ["work"]),
        ], to: files.copilotConfig)
        try files.writeServers(["fallback-only": Server(command: "agentos", args: ["mcp"])],
                               to: files.defaultCopilotConfig)

        let arguments = try await files.run(files.copilot())
        let names = Self.disabledNames(in: arguments)
        #expect(Set(names) == ["agentos", "harness-status"])
        #expect(names.count == 2)
    }

    @Test func copilotUsesDotCopilotWhenNoCopilotHomeIsSpecified() async throws {
        let files = try Fixture()
        defer { files.remove() }
        try files.writeServers(["default-status": Server(command: "agentos", args: ["mcp"])],
                               to: files.defaultCopilotConfig)
        try files.writeServers(["unused-special-home": Server(command: "agentos", args: ["mcp"])],
                               to: files.copilotConfig)

        let arguments = try await files.run(files.copilot(useExplicitHome: false))
        #expect(Self.disabledNames(in: arguments) == ["default-status"])
    }

    @Test func copilotMissingAndInvalidConfigHaveTheSameArgumentsAsAnEmptyConfig() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let runtime = files.copilot()

        try files.writeServers([:], to: files.copilotConfig)
        let emptyArguments = try await files.run(runtime)
        try FileManager.default.removeItem(at: files.copilotConfig)
        let missingArguments = try await files.run(runtime)
        try Data(#"{"mcpServers":{"unfinished":"#.utf8).write(to: files.copilotConfig)
        let invalidArguments = try await files.run(runtime)

        for arguments in [emptyArguments, missingArguments, invalidArguments] {
            #expect(!arguments.contains("--disable-mcp-server"))
        }
        func normalizingPluginDirectory(_ arguments: [String]) -> [String] {
            arguments.indices.map { index in
                let argument = arguments[index]
                return index > 0 && arguments[index - 1] == "--plugin-dir" && argument.hasPrefix("/")
                    ? "<run plugin directory>" : argument
            }
        }
        let expected = normalizingPluginDirectory(emptyArguments)
        #expect(normalizingPluginDirectory(missingArguments) == expected)
        #expect(normalizingPluginDirectory(invalidArguments) == expected)
    }

    @Test func claudeDoesNotLoadMatchingServersOrChangePersonalAndProjectConfig() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let userServers = [
            "user-status": Server(command: "agentos", args: ["mcp"]),
            "user-notes": Server(command: "notes-server", args: []),
        ]
        let localServers = ["local-status": Server(command: "/tools/agentos", args: ["mcp", "/repo"])]
        let projectServers = [
            "project-status": Server(command: "agentos", args: ["mcp", "/repo"]),
            "agentos": Server(command: "issue-search-server", args: []),
        ]
        let userConfig = try JSONEncoder().encode(ClaudeConfig(
            mcpServers: userServers,
            projects: [files.worktree.path: ClaudeProject(mcpServers: localServers,
                                                         enabledMcpjsonServers: Array(projectServers.keys).sorted())]))
        try userConfig.write(to: files.claudeUserConfig)
        try files.writeServers(projectServers, to: files.claudeProjectConfig)
        let projectConfig = try Data(contentsOf: files.claudeProjectConfig)

        let arguments = try await files.run(files.claude())
        #expect(try Data(contentsOf: files.root.appending(path: "user-at-launch.json")) == userConfig)
        #expect(try Data(contentsOf: files.root.appending(path: "project-at-launch.json")) == projectConfig)
        #expect(try Data(contentsOf: files.claudeUserConfig) == userConfig)
        #expect(try Data(contentsOf: files.claudeProjectConfig) == projectConfig)

        let loadedNames: Set<String>
        if arguments.contains("--strict-mcp-config") {
            loadedNames = try files.forwardedClaudeServerNames()
        } else {
            loadedNames = Set(userServers.keys).union(localServers.keys).union(projectServers.keys)
        }
        #expect(loadedNames.isDisjoint(with: ["user-status", "local-status", "project-status"]),
                "Claude would still start one or more configured harness servers: \(loadedNames)")
        #expect(loadedNames.isSuperset(of: ["user-notes", "agentos"]),
                "Claude should still load the unrelated configured servers")
    }

    private static func disabledNames(in arguments: [String]) -> [String] {
        zip(arguments, arguments.dropFirst()).compactMap { $0 == "--disable-mcp-server" ? $1 : nil }
    }

    private struct Server: Encodable {
        let type = "stdio"
        let command: String
        let args: [String]
    }

    private struct ClaudeConfig: Encodable {
        let mcpServers: [String: Server]
        let projects: [String: ClaudeProject]
    }

    private struct ClaudeProject: Encodable {
        let mcpServers: [String: Server]
        let enabledMcpjsonServers: [String]
    }

    private struct Fixture: Sendable {
        let root: URL
        private var home: URL { root.appending(path: "user home") }
        private var copilotHome: URL { root.appending(path: "explicit Copilot home") }
        var worktree: URL { root.appending(path: "run directory") }
        private var executable: URL { root.appending(path: "fake-agent") }
        private var storage: URL { root.appending(path: "run storage") }
        var copilotConfig: URL { copilotHome.appending(path: "mcp-config.json") }
        var defaultCopilotConfig: URL { home.appending(path: ".copilot/mcp-config.json") }
        var claudeUserConfig: URL { home.appending(path: ".claude.json") }
        var claudeProjectConfig: URL { worktree.appending(path: ".mcp.json") }

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "GH-296-\(UUID().uuidString)")
            for directory in [worktree, copilotHome, defaultCopilotConfig.deletingLastPathComponent(), storage] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data(Self.probe.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func remove() {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not clean up MCP run fixture: \(error)") }
        }

        func writeServers(_ servers: [String: Server], to file: URL) throws {
            try JSONEncoder().encode(["mcpServers": servers]).write(to: file)
        }

        func copilot(useExplicitHome: Bool = true) -> AgentOSAdapters.CopilotRuntime {
            AgentOSAdapters.CopilotRuntime(executable: executable.path,
                environment: ["HOME": home.path, "CFFIXED_USER_HOME": home.path,
                              "COPILOT_HOME": useExplicitHome ? copilotHome.path : "", "FIXTURE_AGENT": "copilot"],
                guardStorage: storage, guardCommand: executable, now: { .now })
        }

        func claude() -> AgentOSAdapters.ClaudeCodeRuntime {
            AgentOSAdapters.ClaudeCodeRuntime(executable: executable.path,
                environment: ["HOME": home.path, "CFFIXED_USER_HOME": home.path,
                              "CLAUDE_CONFIG_DIR": "", "FIXTURE_AGENT": "claude"],
                guardStorage: storage, guardCommand: executable, now: { .now })
        }

        func run(_ runtime: any AgentRuntime) async throws -> [String] {
            let request = AgentRuntimeRequest(prompt: "Report MCP launch arguments", directory: worktree)
            let result = try await withHangGuard("MCP runtime fixture finishes") { try await runtime.run(request) }
            try #require(result.outcome == .finished, "The fake \(runtime.name) invocation failed: \(result.output)")
            let data = try Data(contentsOf: root.appending(path: "argv"))
            let arguments = Array(String(decoding: data, as: UTF8.self).components(separatedBy: "\0").dropLast())
            try #require(arguments.contains(request.prompt), "Expected the run's argv, not a version probe")
            return arguments
        }

        func forwardedClaudeServerNames() throws -> Set<String> {
            let configurations = try FileManager.default.contentsOfDirectory(at: root.appending(path: "forwarded"),
                                                                            includingPropertiesForKeys: nil)
            return try configurations.reduce(into: Set<String>()) { names, config in
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: config))
                let servers = try #require((json as? [String: Any])?["mcpServers"] as? [String: Any])
                names.formUnion(servers.keys)
            }
        }

        // Snapshot Claude's MCP inputs during the launch, while run-owned files still exist.
        private static let probe = #"""
            #!/bin/sh
            set -eu
            here=${0%/*}
            if [ "${1:-}" = --version ]; then
              case "$FIXTURE_AGENT" in
                copilot) printf '%s\n' 'GitHub Copilot CLI 1.0.117' ;;
                claude) printf '%s\n' '2.7.41 (Claude Code)' ;;
              esac
              exit 0
            fi
            printf '%s\0' "$@" > "$here/argv"
            if [ "$FIXTURE_AGENT" = copilot ]; then
              printf '%s\n' 'fixture finished'
              exit 0
            fi
            /bin/cp "$HOME/.claude.json" "$here/user-at-launch.json"
            /bin/cp "$PWD/.mcp.json" "$here/project-at-launch.json"
            /bin/mkdir -p "$here/forwarded"
            index=0
            collecting=no
            for argument do
              case "$argument" in
                --) break ;;
                --mcp-config) collecting=yes; continue ;;
                --mcp-config=*) value=${argument#--mcp-config=}; collecting=no ;;
                -*) collecting=no; continue ;;
                *) [ "$collecting" = yes ] || continue; value=$argument ;;
              esac
              index=$((index+1))
              if [ -f "$value" ]; then
                /bin/cp "$value" "$here/forwarded/$index.json"
              else
                printf '%s' "$value" > "$here/forwarded/$index.json"
              fi
            done
            printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"fixture finished"}'

            """#
    }
}
