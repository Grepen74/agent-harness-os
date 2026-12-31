// API: AgentGuardRule.evaluate takes allowedNetworkHosts for the run's role.
// AgentRuntimeGuardRules carries that list to the runtime, which passes it through
// AgentGuardRun to AgentGuardCommand.respond. An empty list means no allowed hosts.
// Review-only part of AC5: the network rule contains no agent-tool-specific code.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_310Tests {
    @Test("Effective guard mode and hook support control network enforcement", arguments: LaunchCase.allCases)
    func anActualRunUsesTheEffectiveModeAndHookSupport(scenario: LaunchCase) async throws {
        var harness = HarnessSettings()
        harness.agentGuard = scenario == .off ? .off : .warn
        let repo = scenario.enforces
            ? RepoConfig(test: .init(command: "fixture"), agents: .init(guard: "enforce"))
            : nil
        let mode = EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main").policy.agentGuard
        try #require(mode == scenario.mode)

        let files = try Files()
        defer { files.remove() }
        let run = try await files.launch(command: "nc -z \(Self.blocked) 443", version: scenario.version,
                                         mode: mode, hosts: scenario.hosts)
        #expect((run.reply != nil) == scenario.attachesHook)
        #expect((run.reply?.denied == true) == (scenario == .blocked))
        if scenario == .blocked {
            #expect(run.reply?.permissionDecisionReason?.contains("agents.network.implementer") == true)
        }
        if scenario == .blocked || scenario == .warn {
            let hit = try #require(run.hits.first { $0.rule == "network-host" })
            #expect(hit.target == Self.blocked)
            #expect(hit.decision == (scenario == .warn ? .warn : .deny))
        } else {
            #expect(!run.hits.contains { $0.rule == "network-host" })
        }
    }

    @Test("Known clients are denied by the network rule only for disallowed hosts",
          arguments: Client.allCases)
    func aKnownClientIsDecidedByItsHost(client: Client) throws {
        let files = try Files()
        defer { files.remove() }
        let call = AgentToolCall(kind: .shell, command: client.command(host: Self.blocked))
        let role = AgentRole.testAuthor
        let denied = AgentGuardRule.evaluate(role: role, scope: files.scope, call: call,
                                             allowedNetworkHosts: [Self.allowed])
        #expect(denied.decision == .deny)
        #expect(denied.rule == "network-host")
        #expect(denied.target == Self.blocked)
        let reason = try #require(denied.reason)
        let setting = "agents.network.\(role.rawValue)"
        #expect(reason.contains(Self.blocked))
        #expect(reason.contains(setting))
        #expect(["allow", "add", "include", "permit"].contains { reason.localizedCaseInsensitiveContains($0) })

        let allowed = AgentGuardRule.evaluate(role: role, scope: files.scope, call: call,
                                              allowedNetworkHosts: [Self.blocked])
        #expect(allowed.rule != "network-host" || allowed.decision != .deny)
    }

    @Test("Every host named by a client must be allowed", arguments: [false, true])
    func aSingleDisallowedHostDeniesAMultiHostCommand(blockedFirst: Bool) throws {
        let files = try Files()
        defer { files.remove() }
        let hosts = blockedFirst ? [Self.blocked, Self.allowed] : [Self.allowed, Self.blocked]
        let command = "curl " + hosts.map { "'https://\($0)/report'" }.joined(separator: " ")

        let blockedRun = files.guardRun(id: "one-blocked", hosts: [Self.allowed])
        let denial = try Self.copilotReply(to: command, run: blockedRun)
        #expect(denial.denied)
        #expect(denial.permissionDecisionReason?.contains(Self.blocked) == true)
        let hits = try AgentGuardCommand.readHits(at: blockedRun.hitRecord)
        #expect(hits.contains { $0.rule == "network-host" && $0.target == Self.blocked && $0.decision == .deny })

        let allowedRun = files.guardRun(id: "all-allowed", hosts: hosts)
        #expect(try !Self.copilotReply(to: command, run: allowedRun).denied)
        let allowedHits = try AgentGuardCommand.readHits(at: allowedRun.hitRecord)
        #expect(!allowedHits.contains { $0.rule == "network-host" })
    }

    @Test("Local operations and URLs in an ordinary argument are not network calls", arguments: [
        "rsync -a ./source/ ./destination/",
        "git clone ./local-repo ./checkout",
        "git ls-remote ./local-repo",
        "printf '%s\\n' 'https://blocked.example.invalid/report'",
    ])
    func localCommandsDoNotGetNetworkDenials(command: String) throws {
        let files = try Files()
        defer { files.remove() }
        let result = AgentGuardRule.evaluate(role: .implementer, scope: files.scope,
                                             call: .init(kind: .shell, command: command), allowedNetworkHosts: [])
        #expect(result.rule != "network-host")
    }

    @Test("Warn mode records the host but lets the command proceed")
    func aDisallowedHostInWarnModeIsRecordedWithoutDenial() throws {
        let files = try Files()
        defer { files.remove() }
        let run = files.guardRun(mode: .warn, hosts: [Self.allowed])
        let reply = try Self.copilotReply(to: "ssh robot@\(Self.blocked)", run: run)
        #expect(!reply.denied)
        let hits = try AgentGuardCommand.readHits(at: run.hitRecord).filter { $0.rule == "network-host" }
        #expect(hits.map(\.target) == [Self.blocked])
        #expect(hits.map(\.decision) == [.warn])
    }

    @Test("The fake tool and Copilot get the same network rulings and hits", arguments: [false, true])
    func aFakeAdapterGetsTheSameNetworkDecisionsAsCopilot(hostIsAllowed: Bool) throws {
        let files = try Files()
        defer { files.remove() }
        let command = "wget 'https://\(Self.blocked)/report'"
        let hosts = hostIsAllowed ? [Self.blocked] : []
        let fake = files.guardRun(id: "fake", hosts: hosts)
        let copilot = files.guardRun(id: "copilot", hosts: hosts)

        let fakeReply = try Self.fakeReply(to: command, run: fake)
        let copilotReply = try Self.copilotReply(to: command, run: copilot)
        #expect(fakeReply.proceed == hostIsAllowed)
        #expect(copilotReply.denied == !fakeReply.proceed)
        #expect(copilotReply.permissionDecisionReason == fakeReply.explanation)
        let fakeHits = try AgentGuardCommand.readHits(at: fake.hitRecord).filter { $0.rule == "network-host" }
        let copilotHits = try AgentGuardCommand.readHits(at: copilot.hitRecord).filter { $0.rule == "network-host" }
        #expect(fakeHits.map(\.decision) == (hostIsAllowed ? [] : [.deny]))
        #expect(fakeHits.map(\.target) == copilotHits.map(\.target))
        #expect(fakeHits.map(\.decision) == copilotHits.map(\.decision))
    }

    @Test("Fixture probe: the launched hook and the fake adapter both enforce the existing git guard")
    func hookFixturesWorkWithAnExistingRule() async throws {
        let files = try Files()
        defer { files.remove() }
        let launched = try await files.launch(command: "git push", version: "1.0.0", mode: .enforce, hosts: [])
        let fakeRun = files.guardRun(id: "probe-fake")
        let fakeReply = try Self.fakeReply(to: "git push", run: fakeRun)
        #expect(launched.reply?.denied == true)
        #expect(!fakeReply.proceed)
        #expect(launched.reply?.permissionDecisionReason == fakeReply.explanation)
        #expect(launched.hits.contains { $0.rule == "destructive-command" && $0.decision == .deny })
    }

    private static let allowed = "allowed.example.invalid"
    private static let blocked = "blocked.example.invalid"

    enum Client: CaseIterable, Sendable {
        case curl, wget, nc, ssh, scp, rsync, ftp, telnet, gitClone, gitLsRemote, python, node

        func command(host: String) -> String {
            switch self {
            case .curl: "curl -I 'https://\(host):8443/report'"
            case .wget: "wget 'https://\(host)/report'"
            case .nc: "nc -z \(host) 443"
            case .ssh: "ssh robot@\(host)"
            case .scp: "scp ./report.txt robot@\(host):/incoming/"
            case .rsync: "rsync -a robot@\(host):/outgoing/ ./reports/"
            case .ftp: "ftp \(host)"
            case .telnet: "telnet \(host) 443"
            case .gitClone: "git clone 'https://\(host)/org/repo.git'"
            case .gitLsRemote: "git ls-remote 'https://\(host)/org/repo.git'"
            case .python: #"python3 -c 'import urllib.request; urllib.request.urlopen("https://\#(host)/report")'"#
            case .node: #"node -e 'fetch("https://\#(host)/report")'"#
            }
        }
    }

    enum LaunchCase: CaseIterable, Sendable {
        case blocked, allowed, unsupported, warn, off

        var version: String { self == .unsupported ? "0.0.1" : "1.0.0" }
        var enforces: Bool { self != .warn && self != .off }
        var mode: AgentGuardMode { enforces ? .enforce : self == .warn ? .warn : .off }
        var attachesHook: Bool { self != .unsupported && self != .off }
        var hosts: [String] { self == .allowed ? [GH_310Tests.blocked] : [GH_310Tests.allowed] }
    }

    private struct CopilotReply: Decodable, Sendable {
        let permissionDecision: String?
        let permissionDecisionReason: String?
        var denied: Bool { permissionDecision == "deny" }
    }

    private struct FakeHook: AgentToolHookAdapter {
        struct Request: Codable { let shellLine: String }
        struct Response: Codable { let proceed: Bool; let explanation: String? }

        func toolCall(from input: Data) throws -> AgentToolCall {
            let request = try JSONDecoder().decode(Request.self, from: input)
            return AgentToolCall(kind: .shell, command: request.shellLine)
        }

        func reply(denialReason: String?) throws -> Data {
            try JSONEncoder().encode(Response(proceed: denialReason == nil, explanation: denialReason))
        }
    }

    private static func copilotInput(_ command: String) throws -> Data {
        let args = try JSONEncoder().encode(["command": command])
        return try JSONEncoder().encode(["toolName": "bash", "toolArgs": String(decoding: args, as: UTF8.self)])
    }

    private static func copilotReply(to command: String, run: AgentGuardRun) throws -> CopilotReply {
        let reply = try AgentGuardCommand.respond(to: copilotInput(command), using: CopilotHookAdapter(), run: run)
        return try JSONDecoder().decode(CopilotReply.self, from: reply)
    }

    private static func fakeReply(to command: String, run: AgentGuardRun) throws -> FakeHook.Response {
        let input = try JSONEncoder().encode(FakeHook.Request(shellLine: command))
        let reply = try AgentGuardCommand.respond(to: input, using: FakeHook(), run: run)
        return try JSONDecoder().decode(FakeHook.Response.self, from: reply)
    }

    private struct Files: Sendable {
        let root: URL
        var worktree: URL { root.appending(path: "worktree") }
        var storage: URL { root.appending(path: "storage") }
        var scope: AgentWriteScope {
            AgentWriteScope(directory: worktree, predictedPaths: [], testArea: "", testFolder: "",
                            recordedTestFiles: [], testsLocked: false)
        }

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "GH-310-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove the GH-310 fixture: \(error)") }
        }

        func guardRun(id: RunID = "direct", mode: AgentGuardMode = .enforce, hosts: [String] = []) -> AgentGuardRun {
            AgentGuardRun(id: id, role: .implementer, mode: mode, scope: scope,
                          liveLog: root.appending(path: "\(id).log"), hitRecord: root.appending(path: "\(id).jsonl"),
                          allowedNetworkHosts: hosts)
        }

        func launch(command: String, version: String, mode: AgentGuardMode, hosts: [String]) async throws
            -> (reply: CopilotReply?, hits: [AgentGuardHit]) {
            let guardConfig = try #require(CopilotGuardConfiguration.forHarness(mode: .enforce, storage: storage))
            let executable = root.appending(path: "copilot")
            let reply = root.appending(path: "reply.json")
            try GH_310Tests.copilotInput(command).write(to: root.appending(path: "input.json"))
            try Self.copilotScript.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let runtime = AgentOSAdapters.CopilotRuntime(executable: executable.path, environment: [
                "COPILOT_HOME": root.appending(path: "copilot-home").path,
                "GH310_ROOT": root.path, "GH310_VERSION": version, "GH310_HELPER": guardConfig.command.path,
            ], guardStorage: storage, guardCommand: guardConfig.command, now: { .now })
            let request = AgentRuntimeRequest(
                prompt: "Fixture tool call", workingDirectory: worktree, extraReadableDirectories: [],
                model: nil, fallbackModels: [], effort: nil, fallbackEfforts: [], deniedTools: [], protectedPaths: [],
                guardRules: .init(mode: mode, role: .implementer, scope: scope, allowedNetworkHosts: hosts),
                timeout: HangGuard.timeout, log: root.appending(path: "runtime.log"), silent: true, runID: "network-fixture")
            let recording = AgentRunRecording()
            let result = try await withHangGuard("the fake Copilot run finishes") {
                try await AgentRunRecording.$current.withValue(recording) { try await runtime.run(request) }
            }
            try #require(result.outcome == .finished, "The fake Copilot run failed: \(result.output)")
            try #require(result.runtimeVersion == version, "The runtime must detect the fixture's hook support.")
            return (try JSONDecoder().decode(CopilotReply?.self, from: Data(contentsOf: reply)), recording.guardHits)
        }

        // Only hand the JSON to the harness helper, never to a shell or network client.
        private static let copilotScript = #"""
            #!/bin/sh
            set -eu
            if [ "${1:-}" = "--version" ]; then
                printf '%s\n' "$GH310_VERSION"
                exit 0
            fi
            while [ "$#" -gt 0 ]; do
                if [ "$1" = "--plugin-dir" ]; then
                    hook=$(/usr/bin/plutil -extract hooks.preToolUse.0.bash raw -o - "$2/hooks/hooks.json")
                    prefix="'$GH310_HELPER' guard --tool copilot --run '"
                    case "$hook" in
                        "$prefix"*"'") manifest=${hook#"$prefix"}; manifest=${manifest%"'"} ;;
                        *) printf '%s\n' 'Unexpected preToolUse command' >&2; exit 1 ;;
                    esac
                    "$GH310_HELPER" guard --tool copilot --run "$manifest" \
                        < "$GH310_ROOT/input.json" > "$GH310_ROOT/reply.json"
                    exit 0
                fi
                shift
            done
            printf '%s\n' 'null' > "$GH310_ROOT/reply.json"
            """# + "\n"
    }
}
