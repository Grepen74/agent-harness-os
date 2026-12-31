// Expected API: AgentRuntimeGuardRules.init(mode:role:scope:allowedNetworkHosts:) accepts the role's
// effective hosts ([String]). CopilotRuntime.run(_:) and ClaudeCodeRuntime.run(_:) use those rules for
// the run's launch permissions and pass the host list to the configured shell hook.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_311Tests {
    private static let allowedHost = "packages.example"
    private static let unlistedHost = "unlisted.example"
    private static let downloaders = ["curl", "wget"]
    private static let protectedPath = "Protected/download.txt"

    @Test(arguments: Runtime.allCases)
    private func enforcedHooksTakeOverCurlAndWget(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: .enforce)
        let hook = try #require(try launch.shellHook(), "The enforcing run must attach its shell hook.")

        for client in Self.downloaders {
            #expect(!launch.denies(client), "\(runtime) must hand \(client) over to the host rule.")
            let reply = try await fixture.reply(to: "\(client) https://\(Self.allowedHost)/archive", via: hook, runtime: runtime)
            #expect(!reply.denied, "The hook must permit \(client) to the allowed host: \(reply.reason ?? "")")
        }
    }

    @Test(arguments: Runtime.allCases)
    private func enforcedHooksDoNotRemoveInstallOrGitDenials(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: .enforce)
        try #require(try launch.shellHook() != nil, "The enforcing run must attach its shell hook.")

        let url = "https://\(Self.allowedHost)/artifact"
        let commands = [
            ("npm install", "npm install \(url).tgz"),
            ("npm i", "npm i \(url).tgz"),
            ("yarn add", "yarn add \(url).tgz"),
            ("pnpm add", "pnpm add \(url).tgz"),
            ("pip install", "pip install \(url).whl"),
            ("pip3 install", "pip3 install \(url).whl"),
            ("gem install", "gem install --source \(url) example"),
            ("brew install", "brew install \(url).rb"),
            ("git fetch", "git fetch \(url).git"),
            ("git pull", "git pull \(url).git"),
            ("git remote", "git remote add origin \(url).git"),
        ]
        for (prefix, command) in commands {
            #expect(launch.denials.contains(runtime.denial(for: prefix)), "\(runtime) must still deny \(command).")
        }
    }

    @Test(arguments: Runtime.allCases, NonEnforcingRun.allCases)
    private func nonEnforcingRunsKeepCurlAndWgetDeniedButDoNotBlockOtherClients(
        _ runtime: Runtime, _ run: NonEnforcingRun
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: run.mode, supportsHooks: run != .unsupported)

        for client in Self.downloaders {
            #expect(launch.denials.contains(runtime.denial(for: client)),
                    "\(runtime) must still deny \(client) https://\(Self.allowedHost)/archive in \(run).")
        }
        let hook = try launch.shellHook()
        if run != .warn {
            #expect(hook == nil, "A run with the guard off or unsupported must not install a shell hook.")
        }
        for (client, command) in [("nc", "nc \(Self.unlistedHost) 443"), ("ssh", "ssh \(Self.unlistedHost)")] {
            #expect(!launch.denies(client), "The fallback denial must not block \(client).")
            if let hook {
                let reply = try await fixture.reply(to: command, via: hook, runtime: runtime)
                #expect(!reply.denied, "\(run) must not block \(command) in the guard.")
            }
        }
    }

    @Test(arguments: Runtime.allCases)
    private func hostRuleStillDeniesCurlAndWgetToUnlistedHosts(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: .enforce)
        let hook = try #require(try launch.shellHook())

        for client in Self.downloaders {
            #expect(!launch.denies(client), "This denial must come from the host rule, not the launcher.")
            let reply = try await fixture.reply(to: "\(client) https://\(Self.unlistedHost)/archive", via: hook, runtime: runtime)
            #expect(reply.denied, "\(client) must not be able to reach an unlisted host.")
            #expect(reply.reason?.contains(Self.unlistedHost) == true, "The denial must explain which host was refused.")
        }
    }

    @Test(arguments: Runtime.allCases)
    private func explicitlyDeniedCurlAndWgetStayDeniedOnAnAllowedHost(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let extraDenials = Self.downloaders.map { "shell(\($0))" }
        let launch = try await fixture.launch(runtime, mode: .enforce, extraDenials: extraDenials)
        try #require(try launch.shellHook() != nil)

        for client in Self.downloaders {
            #expect(launch.denials.contains(runtime.denial(for: client)),
                    "An explicit denial must still block \(client) https://\(Self.allowedHost)/archive.")
        }
    }

    @Test(arguments: Runtime.allCases)
    private func anAllowedHostDoesNotOverrideTheGuardsProtectedPathDenial(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: .enforce)
        let hook = try #require(try launch.shellHook())

        for client in Self.downloaders {
            let command = "\(client) https://\(Self.allowedHost)/archive > \(Self.protectedPath)"
            let reply = try await fixture.reply(to: command, via: hook, runtime: runtime)
            #expect(reply.denied, "The allowed host must not override the protected-path rule.")
            #expect(reply.reason?.contains(Self.protectedPath) == true, "The denial must name the protected path.")
        }
    }

    @Test(arguments: Runtime.allCases)
    private func fixtureCapturesTheLaunchAndExercisesAnExistingGuardRule(_ runtime: Runtime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launch = try await fixture.launch(runtime, mode: .enforce, extraDenials: ["shell(rm)"])
        #expect(launch.denials.contains(runtime.denial(for: "rm")))
        let hook = try #require(try launch.shellHook())
        let allowed = try await fixture.reply(to: "printf fixture", via: hook, runtime: runtime)
        let denied = try await fixture.reply(to: "printf fixture > \(Self.protectedPath)", via: hook, runtime: runtime)
        #expect(!allowed.denied)
        #expect(denied.denied)
        #expect(denied.reason?.contains(Self.protectedPath) == true)
    }

    private enum NonEnforcingRun: String, CaseIterable, Sendable {
        case warn, off, unsupported

        var mode: AgentGuardMode {
            switch self {
            case .warn: .warn
            case .off: .off
            case .unsupported: .enforce
            }
        }
    }

    private enum Runtime: String, CaseIterable, Sendable {
        case copilot
        case claude = "claude-code"

        func version(supportsHooks: Bool) -> String {
            switch self {
            case .copilot: supportsHooks ? "1.42.7" : "0.0.400"
            case .claude: supportsHooks ? "2.1.72" : "1.0.37"
            }
        }

        func denial(for command: String) -> String {
            switch self {
            case .copilot: "shell(\(command))"
            case .claude: "Bash(\(command):*)"
            }
        }

        func shellInput(_ command: String) throws -> Data {
            let fields: [String: Any] = switch self {
            case .copilot: ["toolName": "bash", "toolArgs": ["command": command]]
            case .claude: ["tool_name": "Bash", "tool_input": ["command": command]]
            }
            return try JSONSerialization.data(withJSONObject: fields)
        }
    }

    private struct Launch {
        let runtime: Runtime
        let arguments: [String]
        let settingsCapture: URL

        var denials: [String] {
            switch runtime {
            case .copilot: values(for: "--deny-tool")
            case .claude:
                arguments.indices.filter { arguments[$0] == "--disallowedTools" }.flatMap { index in
                    arguments.dropFirst(index + 1).prefix { !$0.hasPrefix("-") }
                }
            }
        }

        func denies(_ command: String) -> Bool {
            denials.contains(runtime.denial(for: command)) || denials.contains(runtime == .copilot ? "shell" : "Bash")
        }

        func shellHook() throws -> String? {
            switch runtime {
            case .copilot:
                for plugin in values(for: "--plugin-dir") {
                    let config = URL(filePath: plugin).appending(path: "hooks/hooks.json")
                    let hooks = try JSONDecoder().decode(CopilotHooks.self, from: Data(contentsOf: config))
                    if let hook = hooks.hooks["preToolUse"]?.first(where: { $0.type == "command" })?.bash {
                        return hook
                    }
                }
            case .claude:
                if !values(for: "--settings").isEmpty {
                    let data = try Data(contentsOf: settingsCapture)
                    let config = try JSONDecoder().decode(ClaudeHooks.self, from: data)
                    let groups = config.hooks?["PreToolUse"] ?? []
                    for group in groups where group.matchesBash {
                        if let hook = group.hooks.first(where: { $0.type == "command" })?.command {
                            return hook
                        }
                    }
                }
            }
            return nil
        }

        private func values(for flag: String) -> [String] {
            arguments.indices.compactMap { index in
                let argument = arguments[index]
                if argument.hasPrefix(flag + "=") { return String(argument.dropFirst(flag.count + 1)) }
                guard argument == flag, index + 1 < arguments.count else { return nil }
                return arguments[index + 1]
            }
        }

        private struct CopilotHooks: Decodable {
            struct Hook: Decodable {
                let type: String
                let bash: String?
            }
            let hooks: [String: [Hook]]
        }

        private struct ClaudeHooks: Decodable {
            struct Group: Decodable {
                struct Hook: Decodable {
                    let type: String
                    let command: String?
                }
                let matcher: String?
                let hooks: [Hook]

                var matchesBash: Bool {
                    guard let matcher, !matcher.isEmpty, matcher != "*" else { return true }
                    return "Bash".range(of: matcher, options: .regularExpression) != nil
                }
            }
            let hooks: [String: [Group]]?
        }
    }

    private struct HookReply: Decodable {
        private struct Decision: Decodable {
            let permissionDecision: String?
            let permissionDecisionReason: String?
        }

        private let permissionDecision: String?
        private let permissionDecisionReason: String?
        private let hookSpecificOutput: Decision?

        var denied: Bool { (hookSpecificOutput?.permissionDecision ?? permissionDecision) == "deny" }
        var reason: String? { hookSpecificOutput?.permissionDecisionReason ?? permissionDecisionReason }
    }

    private struct Fixture: Sendable {
        let root: URL
        var executable: URL { root.appending(path: "fake-agent") }
        var storage: URL { root.appending(path: "guard storage") }
        var arguments: URL { root.appending(path: "argv") }
        var settingsCapture: URL { root.appending(path: "settings-copy.json") }
        var environment: [String: String] {
            ["HOME": root.path, "CFFIXED_USER_HOME": root.path, "COPILOT_HOME": root.path,
             "CLAUDE_CONFIG_DIR": root.path, "GH311_ARGV": arguments.path,
             "GH311_SETTINGS_CAPTURE": settingsCapture.path]
        }

        init() throws {
            let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH311_SCRATCH"].map { URL(filePath: $0) }
                ?? FileManager.default.temporaryDirectory
            root = scratch.resolvingSymlinksInPath().appending(path: "GH-311-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not clean up the network-policy fixture: \(error)") }
        }

        func launch(_ kind: Runtime, mode: AgentGuardMode, supportsHooks: Bool = true,
                    extraDenials: [String] = []) async throws -> Launch {
            let version = kind.version(supportsHooks: supportsHooks)
            let script = #"""
                #!/bin/sh
                set -eu
                if [ "${1:-}" = --version ]; then
                    printf '%s\n' '\#(version)'
                    exit 0
                fi
                printf '%s\000' "$@" > "$GH311_ARGV"
                while [ "$#" -gt 0 ]; do
                    case "$1" in
                        --settings) /bin/cat "$2" > "$GH311_SETTINGS_CAPTURE"; shift ;;
                        --settings=*) /bin/cat "${1#*=}" > "$GH311_SETTINGS_CAPTURE" ;;
                    esac
                    shift
                done
                printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Fixture finished."}'
                """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let command = try helper()
            let runtime: any AgentRuntime = switch kind {
            case .copilot:
                AgentOSAdapters.CopilotRuntime(executable: executable.path, environment: environment,
                                               guardStorage: storage, guardCommand: command, now: { .now })
            case .claude:
                AgentOSAdapters.ClaudeCodeRuntime(executable: executable.path, environment: environment,
                                                  guardStorage: storage, guardCommand: command, now: { .now })
            }
            let scope = AgentWriteScope(directory: root, predictedPaths: ["Sources/"], testArea: "Tests/",
                                        testFolder: "Tests/Acceptance", recordedTestFiles: [], testsLocked: true,
                                        protectedPaths: ["Protected/"])
            let request = AgentRuntimeRequest(prompt: "Report the fixture launch.", workingDirectory: root,
                extraReadableDirectories: [], model: nil, fallbackModels: [], effort: nil, fallbackEfforts: [],
                deniedTools: HarnessSettings.deniedTools + extraDenials, protectedPaths: ["Protected/"],
                guardRules: .init(mode: mode, role: .implementer, scope: scope, allowedNetworkHosts: [GH_311Tests.allowedHost]),
                timeout: HangGuard.timeout, log: root.appending(path: "agent.log"), silent: true)
            let result = try await withHangGuard("\(kind) launch") { try await runtime.run(request) }
            try #require(result.outcome == .finished, "\(kind) did not launch: \(result.output)")
            try #require(result.runtimeVersion == version, "\(kind) must report the requested tool version.")
            let argv = try Data(contentsOf: arguments).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            return Launch(runtime: kind, arguments: argv, settingsCapture: settingsCapture)
        }

        func reply(to command: String, via hook: String, runtime: Runtime) async throws -> HookReply {
            let helper = try helper()
            let prefix = "'\(helper.path.replacingOccurrences(of: "'", with: "'\\''"))' guard --tool \(runtime.rawValue) --run '"
            try #require(hook.hasPrefix(prefix) && hook.hasSuffix("'"), "Expected the installed harness guard: \(hook)")
            let manifest = String(hook.dropFirst(prefix.count).dropLast()).replacingOccurrences(of: "'\\''", with: "'")
            let input = root.appending(path: "hook-input-\(UUID().uuidString).json")
            try runtime.shellInput(command).write(to: input)
            // Only send the candidate command as hook input; never execute it or evaluate the generated hook string.
            let result = try await ProcessRunner.run("/bin/sh",
                ["-c", #"exec "$@" < "$GH311_INPUT""#, "fixture", helper.path, "guard",
                 "--tool", runtime.rawValue, "--run", manifest],
                in: root, timeout: HangGuard.timeout, log: root.appending(path: "hook-output.log"),
                environment: environment.merging(["GH311_INPUT": input.path]) { _, value in value })
            try #require(result.status == 0 && !result.timedOut, "The harness guard failed: \(result.output)")
            return try JSONDecoder().decode(HookReply.self, from: Data(result.output.utf8))
        }

        private func helper() throws -> URL {
            let config = try #require(CopilotGuardConfiguration.forHarness(mode: .enforce, storage: storage))
            try #require(FileManager.default.isExecutableFile(atPath: config.command.path),
                         "SwiftPM must build the agentos helper beside the test bundle.")
            return config.command
        }
    }
}
