import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_309Tests {
    enum Backend: String, CaseIterable, Sendable {
        case copilot
        case claude = "claude-code"

        var executable: String { self == .copilot ? "copilot" : "claude" }
    }

    enum GuardScenario: CaseIterable, Sendable {
        case enforce, warn, off, hooksUnsupported

        var mode: AgentGuardMode {
            switch self {
            case .enforce, .hooksUnsupported: .enforce
            case .warn: .warn
            case .off: .off
            }
        }

        var version: String { self == .hooksUnsupported ? "0.1.0" : "2.1.80" }
    }

    enum RoleRun: CaseIterable, Sendable {
        case decomposer, testAuthor, implementer, reviewer, diagnoser, owner

        var expectedNetwork: AgentNetworkAccess {
            switch self {
            case .decomposer: .hosts(["breakdown.example"])
            case .testAuthor, .diagnoser: .none
            case .implementer: .hosts(["docs.example", "*.packages.example"])
            case .reviewer: .hosts(["review.example"])
            case .owner: .hosts(["owner.example"])
            }
        }

        var answer: String {
            switch self {
            case .decomposer: #"{"questions":["Which fixture should be used?"]}"#
            case .reviewer: #"{"passed":true,"findings":[]}"#
            case .diagnoser: #"{"cause":"Fixture","nextStep":"Run the fixture"}"#
            case .testAuthor, .implementer, .owner: ""
            }
        }

        func launch(_ team: AgentTeam, in directory: URL) async throws {
            let spec = NodeSpec(id: "wn-fixture", kind: .leaf, title: "Runtime fixture", intent: "Exercise the runtime.",
                                acceptanceCriteria: ["Use the fixture."], touches: ["Sources"])
            let task = AgentTask(spec: spec, run: UUID().uuidString, directory: directory,
                                 testFolder: "Tests/Fixture", scratchDirectory: directory)
            switch self {
            case .decomposer:
                _ = try await team.decomposer.proposeChildren(.init(spec: spec, codebase: directory))
            case .testAuthor:
                _ = try await team.testAuthor.writeAcceptanceTests(task)
            case .implementer:
                _ = try await team.implementer.implement(task)
            case .owner:
                let owner = try #require(team.owner)
                _ = try await owner.build(task)
            case .reviewer:
                let reviewer = try #require(team.reviewer)
                _ = try await reviewer.review(.init(stage: .change, spec: spec, acceptanceTests: [:],
                    context: .init(baseBranch: "main", commit: "candidate", fullDiff: "", changedFiles: [],
                                   recentChanges: [], uiEvidence: nil), directory: directory))
            case .diagnoser:
                let diagnoser = try #require(team.diagnoser)
                _ = try await diagnoser.diagnose(.init(ticketKey: "fixture", title: spec.title,
                    acceptanceCriteria: spec.acceptanceCriteria, escalation: "Explain the fixture", history: [],
                    logs: [], directory: directory, log: nil))
            }
        }
    }

    struct ClaudeSettings: Decodable {
        struct Permissions: Decodable {
            let allow: [String]?
            let ask: [String]?
            let deny: [String]?
            let defaultMode: String?
        }
        let permissions: Permissions?
        let env: [String: String]?
    }

    struct Launch {
        let arguments: [String]

        func flagCount(_ flag: String) -> Int {
            arguments.filter { $0 == flag || $0.hasPrefix(flag + "=") }.count
        }

        func values(for flag: String, variadic: Bool = false) -> [String] {
            arguments.indices.flatMap { index -> [String] in
                let argument = arguments[index]
                let attached = argument.hasPrefix(flag + "=")
                guard attached || argument == flag else { return [] }
                let following = arguments.dropFirst(index + 1).prefix { !$0.hasPrefix("-") }
                let first = attached ? [String(argument.dropFirst(flag.count + 1))] : []
                return first + (variadic ? Array(following) : (attached ? [] : Array(following.prefix(1))))
            }
        }
    }

    struct Fixture: Sendable {
        private let root: URL
        var worktree: URL { root.appending(path: "worktree") }
        var storage: URL { root.appending(path: "guard storage") }
        var tool: URL { root.appending(path: "fake tool") }
        private var home: URL { root.appending(path: "isolated home") }

        init() throws {
            let scratch = ProcessInfo.processInfo.environment["GH309_SCRATCH"].map { URL(filePath: $0) }
                ?? FileManager.default.temporaryDirectory
            root = scratch.resolvingSymlinksInPath().appending(path: "GH-309-\(UUID().uuidString)")
            for path in [worktree, storage, home] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            let script = #"""
                #!/bin/sh
                set -eu
                if [ "${1:-}" = --version ]; then
                    printf '%s\n' "$GH309_TOOL_VERSION"
                    exit 0
                fi
                here=$(/usr/bin/dirname "$0")
                printf '%s\0' "$@" > "$here/arguments"
                copilot_settings="${COPILOT_HOME:-$HOME/.copilot}/settings.json"
                if [ -f "$copilot_settings" ]; then
                    /bin/cat "$copilot_settings" > "$here/copilot-settings-copy.json"
                else
                    printf '{}\n' > "$here/copilot-settings-copy.json"
                fi
                printf '%s\n' "${COPILOT_ALLOW_ALL:-}" "${COPILOT_ASSISTED_APPROVAL:-}" > "$here/copilot-approval-env"
                if [ -f .claude/settings.json ]; then
                    /bin/cat .claude/settings.json > "$here/claude-project-settings-copy.json"
                fi
                while [ "$#" -gt 0 ]; do
                    case "$1" in
                        --settings) /bin/cat "$2" > "$here/settings-copy.json"; shift ;;
                        --settings=*) /bin/cat "${1#*=}" > "$here/settings-copy.json" ;;
                    esac
                    shift
                done
                printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Fixture tool finished."}'
                """#
            try Data((script + "\n").utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }

        func environment(_ scenario: GuardScenario) -> [String: String] {
            ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "COPILOT_HOME": home.path,
             "CLAUDE_CONFIG_DIR": home.path, "GH309_TOOL_VERSION": scenario.version]
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove the runtime fixture: \(error)") }
        }

        func launch(_ runtime: any AgentRuntime, network: AgentNetworkAccess, scenario: GuardScenario) async throws -> Launch {
            let scope = AgentWriteScope(directory: worktree, predictedPaths: [], testArea: "", testFolder: "",
                                        recordedTestFiles: [], testsLocked: false)
            let runID = UUID().uuidString
            let request = AgentRuntimeRequest(prompt: "Fixture tool launch", workingDirectory: worktree,
                extraReadableDirectories: [], model: nil, fallbackModels: [], effort: nil, fallbackEfforts: [],
                deniedTools: [], protectedPaths: [], guardRules: .init(mode: scenario.mode, role: .implementer, scope: scope),
                network: network, timeout: HangGuard.timeout, log: root.appending(path: "\(runID).log"), silent: true,
                runID: runID)
            let result = try await runtime.run(request)
            try #require(result.outcome == .finished, "\(runtime.name) did not finish: \(result.output)")
            try #require(result.output.contains("Fixture tool finished."), "The fake CLI did not return its result.")
            try #require(result.runtimeVersion == scenario.version, "The fixture supplied the requested CLI version.")
            let data = try Data(contentsOf: root.appending(path: "arguments"))
            let arguments = String(decoding: data, as: UTF8.self).components(separatedBy: "\0").dropLast()
            return Launch(arguments: Array(arguments))
        }

        func capturedSettings() throws -> Data {
            try Data(contentsOf: root.appending(path: "settings-copy.json"))
        }

        func seedCopilotApproval(_ url: String) throws {
            let settings = try JSONSerialization.data(withJSONObject: ["allowedUrls": [url]])
            try settings.write(to: home.appending(path: "settings.json"))
        }

        func capturedCopilotApprovals() throws -> [String] {
            struct Settings: Decodable { let allowedUrls: [String]? }
            let data = try Data(contentsOf: root.appending(path: "copilot-settings-copy.json"))
            return try JSONDecoder().decode(Settings.self, from: data).allowedUrls ?? []
        }

        func capturedCopilotApprovalSwitches() throws -> [String] {
            try String(contentsOf: root.appending(path: "copilot-approval-env"), encoding: .utf8)
                .components(separatedBy: .newlines)
        }

        func seedClaudeProjectSettings(_ json: Data) throws {
            let directory = worktree.appending(path: ".claude")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try json.write(to: directory.appending(path: "settings.json"))
        }

        func capturedClaudeProjectSettings() throws -> Data {
            try Data(contentsOf: root.appending(path: "claude-project-settings-copy.json"))
        }
    }
}
