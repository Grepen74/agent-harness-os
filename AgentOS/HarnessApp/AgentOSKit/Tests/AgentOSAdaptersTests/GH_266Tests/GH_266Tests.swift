// API: RepoConfig and EffectivePolicy resolve agents.runtime and runtime-specific models for
// ReadinessRules and PolicyPane. RepositorySession.agentTeam(policy:locate:) is the app-facing
// factory: the locator is passed "claude" or "copilot". Completed Claude runs expose the actual
// model and effort (or "default" when no explicit effort was applied) in RecordedRunConfiguration.
// Review-only AC5 portion: the app's repository start path calls that factory.
// Review-only AC6 (also GH-197 AC8): both docs describe selection, models, effort, token and USD usage,
// unit-specific budgets and the guard.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_266Tests {
    @MainActor
    @Test(arguments: [nil, "copilot", "claude-code"] as [String?])
    func supportedRuntimesShowTheirEffectiveValueAndSourceInPolicy(_ requested: String?) throws {
        let json = Self.configJSON(runtime: requested)
        let config = try RepoConfig.parse(json).config
        #expect(config.agents?.runtime == requested)
        var policy = Self.resolve(config)
        let runtime = requested ?? "copilot"
        let source: EffectiveSetting.Source = requested == nil ? .harness : .repo
        #expect(policy.agentRuntime == runtime)
        #expect(!policy.problems.contains { $0.check == "agents.runtime" && $0.severity == .blocker })

        let row = try #require(policy.settings.first { $0.name == "Agent runtime" })
        #expect(row.value == runtime)
        #expect(row.source == source)
        policy.settings = [row]
        let model = HarnessViewModel()
        model.policy = policy
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))
        #expect(RenderedUI.shows("Agent runtime", in: text))
        #expect(RenderedUI.shows(runtime, in: text), "Missing effective runtime in Policy:\n\(text)")
        #expect(Self.hasLine(source.rawValue, in: text) || RenderedUI.shows(row.name + source.rawValue, in: text),
                "Missing runtime source in Policy:\n\(text)")
    }

    @Test
    func anUnknownRuntimeBlocksReadinessAndNamesBothChoices() throws {
        let rejected = "nightjar-runtime"
        let findings = Self.findings(Self.configJSON(runtime: rejected))
        let finding = try #require(findings.first { $0.check == "agents.runtime" && $0.severity == .blocker })
        let message = Self.message(finding)
        #expect(message.contains(rejected))
        #expect(message.contains("copilot"))
        #expect(message.contains("claude-code"))
    }

    @Test(arguments: [nil, "copilot", "claude-code"] as [String?])
    func theAppSessionFactorySelectsTheExecutableForItsEffectiveRuntime(_ requested: String?) async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let config = try RepoConfig.parse(Self.configJSON(runtime: requested)).config
        let isClaude = requested == "claude-code"
        let selected = isClaude ? cli.claude : cli.copilot
        let unselected = isClaude ? cli.copilot : cli.claude
        let policy = Self.resolve(config)
        let otherExecutableOnly = RepositorySession.agentTeam(policy: policy) { executable in
            executable == unselected.lastPathComponent ? unselected.path : nil
        }
        #expect(otherExecutableOnly == nil, "Do not fall back to the other agent runtime.")
        let team = try #require(RepositorySession.agentTeam(policy: policy, locate: cli.locate))
        #expect(team.runtime?.name == (isClaude ? "claude-code" : "copilot"))
        try await withHangGuard("app session runs the chosen executable") {
            try await cli.run(.decomposer, on: team, expectedExecutable: selected.lastPathComponent)
        }
        #expect(try !cli.invocations(of: selected).isEmpty, "The chosen executable must handle the prompt.")
        #expect(try cli.invocations(of: unselected).isEmpty, "The other executable must not handle the prompt.")
    }

    @Test(arguments: Job.allCases)
    private func claudeRunsEachRoleAndReturnsItsResultWithReadOnlyRolesRestricted(_ job: Job) async throws {
        let cli = try CLI(job: job)
        defer { cli.remove() }
        let team = try Self.claudeTeam(cli)
        try await withHangGuard("Claude Code \(job.rawValue) result") {
            try await cli.run(job, on: team, expectedExecutable: "claude")
        }

        let calls = try cli.invocations(of: cli.claude)
        try #require(!calls.isEmpty, "\(job) must start the fake claude executable.")
        #expect(try cli.invocations(of: cli.copilot).isEmpty)
        if job.isReadOnly {
            for call in calls {
                let denied = Self.deniedTools(in: call)
                for tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] {
                    #expect(denied.contains(tool), "\(job) must deny \(tool) even with the guard off.")
                }
                if job == .diagnoser { #expect(denied.contains("Bash"), "Diagnosis must deny the shell.") }
            }
        }
    }

    @Test(arguments: Job.allCases)
    private func everyClaudeRoleUsesClaudeDefaultsAndRetriesWithAClaudeFallback(_ job: Job) async throws {
        let cli = try CLI(job: job, rejectFirstModel: true)
        defer { cli.remove() }
        let team = try Self.claudeTeam(cli)
        try await withHangGuard("Claude model fallback for \(job.rawValue)") {
            try await cli.run(job, on: team, expectedExecutable: "claude")
        }

        let calls = try cli.invocations(of: cli.claude)
        let models = calls.map { Self.option("--model", in: $0) }
        try #require(models.count >= 2, "A model-unavailable response must cause \(job) to try a fallback.")
        #expect(models[0] != models[models.count - 1], "The fallback must not repeat the unavailable choice.")
        for model in models.compactMap({ $0 }) {
            #expect(["sonnet", "opus", "haiku", "default"].contains(model) || model.hasPrefix("claude-"),
                    "Claude Code must not inherit a Copilot model for \(job): \(model)")
        }
    }
}

private extension GH_266Tests {
    enum Job: String, CaseIterable, Sendable {
        case decomposer, testAuthor, implementer, owner, acceptanceReview, changeReview, verificationReview, diagnoser

        var isReadOnly: Bool {
            switch self {
            case .acceptanceReview, .changeReview, .verificationReview, .diagnoser: true
            default: false
            }
        }

        var writesTests: Bool { self == .testAuthor || self == .owner }
        var writesChange: Bool { self == .implementer || self == .owner }

        func output(from executable: String) -> String {
            switch self {
            case .decomposer:
                #"{"children":[{"title":"Preview from \#(executable)","acceptanceCriteria":["Use the fixture."],"touches":[]}]}"#
            case .acceptanceReview, .changeReview:
                #"{"passed":false,"findings":["Finding from \#(rawValue)."]}"#
            case .verificationReview:
                #"{"passed":true,"findings":[],"followUps":["Follow-up from verificationReview."]}"#
            case .diagnoser:
                #"{"cause":"Cause from \#(executable)","nextStep":"Inspect the fixture and add harness:retry."}"#
            case .testAuthor, .implementer, .owner:
                "Saved the fixture files and the report."
            }
        }
    }

    struct CLI: Sendable {
        static let version = "2.1.147"
        static let reportedModel = "claude-opus-4-6"
        static let testFile = "Tests/FixtureTests/FixtureTests.swift"
        static let changeFile = "Sources/FixtureValue.swift"
        static let testSource = "import Testing\n@Test func fixtureValue() { #expect(1 + 1 == 2) }\n"
        static let changeSource = "func fixtureValue() -> Int { 42 }\n"

        let root: URL
        var claude: URL { root.appending(path: "claude") }
        var copilot: URL { root.appending(path: "copilot") }

        init(job: Job = .decomposer, rejectFirstModel: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appending(path: "GH-266-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                // Keep preview snapshot discovery from finding the real enclosing checkout.
                try "gitdir: unavailable\n".write(to: root.appending(path: ".git"), atomically: true, encoding: .utf8)
                try install(claude, for: job, rejectFirstModel: rejectFirstModel)
                try install(copilot, for: job, rejectFirstModel: false)
            } catch {
                remove()
                throw error
            }
        }

        func locate(_ name: String) -> String? {
            switch name {
            case "claude": claude.path
            case "copilot": copilot.path
            default: nil
            }
        }

        func remove() {
            do { try FileManager.default.removeItem(at: root) } catch {
                Issue.record("Could not clean up the CLI fixture: \(error)")
            }
        }

        func invocations(of executable: URL) throws -> [[String]] {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(executable.lastPathComponent + ".call.") }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .map { url in
                    try String(contentsOf: url, encoding: .utf8).split(separator: "\0").map(String.init)
                }
        }

        func run(_ job: Job, on team: AgentTeam, expectedExecutable: String) async throws {
            let spec = NodeSpec(
                id: "wn-fixture", kind: .leaf, title: "Runtime fixture", intent: "Exercise the role",
                acceptanceCriteria: ["Use the fixture."], touches: ["Sources"])
            let log = root.appending(path: "run.log")
            let scratch = root.appending(path: "scratch")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let task = AgentTask(
                spec: spec, run: "run-fixture", directory: root, testFolder: "Tests/FixtureTests",
                scratchDirectory: scratch, log: log)
            switch job {
            case .decomposer:
                let result = try await team.decomposer.proposeChildren(.init(spec: spec, log: log, codebase: root))
                #expect(result.children.contains { $0.title == "Preview from \(expectedExecutable)" })
            case .testAuthor:
                let report = try await team.testAuthor.writeAcceptanceTests(task)
                try expectWriteResult(report, for: job)
            case .implementer:
                let result = try await team.implementer.implement(task)
                let report = try #require(result as? AgentReport)
                try expectWriteResult(report, for: job)
            case .owner:
                let owner = try #require(team.owner)
                let report = try await owner.own(task)
                try expectWriteResult(report, for: job)
            case .acceptanceReview, .changeReview, .verificationReview:
                let reviewer = try #require(team.reviewer ?? team.singleOwnerReviewer)
                let verdict = try await reviewer.review(
                    ReviewRequest(
                        stage: job == .acceptanceReview ? .acceptanceTests : .change, spec: spec, acceptanceTests: [:],
                        context: ReviewContext(
                            baseBranch: "main", commit: "candidate", fullDiff: "+ fixture",
                            changedFiles: [Self.changeFile], recentChanges: [], uiEvidence: nil),
                        directory: root, log: log,
                        checkResults: job == .verificationReview
                            ? [CheckResult(name: "Fixture checks", passed: true, summary: "Passed")] : []))
                #expect(verdict.passed == (job == .verificationReview))
                if job == .verificationReview {
                    #expect(verdict.followUps?.contains("Follow-up from verificationReview.") == true)
                } else {
                    #expect(verdict.findings.contains("Finding from \(job.rawValue)."))
                }
            case .diagnoser:
                let diagnoser = try #require(team.diagnoser)
                let result = try await diagnoser.diagnose(
                    .init(
                        ticketKey: "FIXTURE-1", title: spec.title, acceptanceCriteria: spec.acceptanceCriteria,
                        escalation: "Explain the fixture.", history: [], logs: [], directory: root, log: log))
                #expect(result.cause == "Cause from \(expectedExecutable)")
                #expect(result.nextStep == "Inspect the fixture and add harness:retry.")
            }
        }

        private func expectWriteResult(_ report: AgentReport, for job: Job) throws {
            #expect(report.assumptions.contains("Saved \(job.rawValue) fixture."))
            if job.writesTests {
                #expect(try String(contentsOf: root.appending(path: Self.testFile), encoding: .utf8) == Self.testSource)
            }
            if job.writesChange {
                #expect(
                    try String(contentsOf: root.appending(path: Self.changeFile), encoding: .utf8) == Self.changeSource)
            }
        }

        private func install(_ executable: URL, for job: Job, rejectFirstModel: Bool) throws {
            let name = executable.lastPathComponent
            let isClaude = name == "claude"
            let output = job.output(from: name)
            let reply = isClaude ? try Self.claudeResult(output) : output
            let versionOutput = isClaude ? "\(Self.version) (Claude Code)" : "GitHub Copilot CLI 1.0.50"
            var writes = ""
            if job.writesTests || job.writesChange {
                writes += #"[ . -ef "${0%/*}" ] || { printf '%s\n' 'Fake agent was not started in its fixture directory.' >&2; exit 65; }"# + "\n"
            }
            if job.writesTests { writes += Self.writeFile(Self.testFile, Self.testSource) }
            if job.writesChange { writes += Self.writeFile(Self.changeFile, Self.changeSource) }
            if job.writesTests || job.writesChange {
                writes += Self.writeFile(
                    ".agentos-report.json", #"{"assumptions":["Saved \#(job.rawValue) fixture."]}"#)
            }
            let script = """
                #!/bin/sh
                set -eu
                case "${1-}" in
                    --version) printf '%s\\n' '\(versionOutput)'; exit 0 ;;
                    --help) printf '%s\\n' 'Options: --effort <level> --model <model>'; exit 0 ;;
                esac
                number=1
                while [ -e "$0.call.$number" ]; do number=$((number + 1)); done
                printf '%s\\0' "$@" > "$0.call.$number"
                if [ '\(rejectFirstModel ? "yes" : "no")' = yes ] && [ "$number" -eq 1 ]; then
                    printf '%s\\n' '{"type":"result","subtype":"success","is_error":true,"result":"There is an issue with the selected model. It may not exist or you may not have access to it.","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0}}'
                    exit 1
                fi
                \(writes)
                /bin/cat <<'RESULT'
                \(reply)
                RESULT
                """
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        private static func writeFile(_ path: String, _ contents: String) -> String {
            let parent = (path as NSString).deletingLastPathComponent
            let mkdir = parent.isEmpty ? "" : "/bin/mkdir -p '\(parent)'\n"
            return mkdir + "/bin/cat > '\(path)' <<'FIXTURE'\n\(contents.trimmingCharacters(in: .newlines))\nFIXTURE\n"
        }

        private static func claudeResult(_ output: String) throws -> String {
            let usage = [
                "input_tokens": 11, "output_tokens": 3, "cache_creation_input_tokens": 0,
                "cache_read_input_tokens": 0,
            ]
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "result", "subtype": "success", "is_error": false, "result": output,
                "duration_ms": 12, "duration_api_ms": 10, "num_turns": 1, "session_id": UUID().uuidString,
                "total_cost_usd": 0.005, "usage": usage,
                "modelUsage": [Self.reportedModel: ["inputTokens": 11, "outputTokens": 3, "costUSD": 0.005]],
            ])
            return String(decoding: data, as: UTF8.self)
        }
    }
}

extension GH_266Tests {
    @Test
    func modelOverridesAreValidatedAgainstClaudeRatherThanCopilotSettings() throws {
        let accepted = Self.configJSON(runtime: "claude-code", model: "opus")
        let rejected = Self.configJSON(runtime: "claude-code", model: Self.copilotOnlyModel)
        let goodPolicy = Self.resolve(try RepoConfig.parse(accepted).config)
        #expect(goodPolicy.agentModels[.decomposer] == "opus")
        #expect(!Self.findings(accepted).contains { $0.severity == .blocker && Self.message($0).contains("opus") })

        let badPolicy = Self.resolve(try RepoConfig.parse(rejected).config)
        #expect(badPolicy.agentModels[.decomposer] != Self.copilotOnlyModel)
        let finding = try #require(Self.findings(rejected).first {
            $0.severity == .blocker && Self.message($0).contains(Self.copilotOnlyModel)
        }, "Selecting a Copilot-only model for Claude Code must block readiness.")
        let message = Self.message(finding)
        for alias in ["sonnet", "opus", "haiku"] { #expect(message.contains(alias), "\(message)") }
    }

    @Test(arguments: [ReasoningEffort.high, .minimal])
    func completedRunConfigurationRecordsDetectedClaudeVersionActualModelAndAppliedEffort(
        _ requestedEffort: ReasoningEffort
    ) async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let config = try RepoConfig.parse(Self.configJSON(runtime: "claude-code", model: "opus")).config
        var harness = Self.harness
        harness.efforts[.decomposer] = requestedEffort
        let policy = Self.resolve(config, harness: harness)
        let team = try #require(RepositorySession.agentTeam(policy: policy, locate: cli.locate))
        let location = RepositoryLocation(root: cli.root, identity: "GH-266", branch: "main",
                                          commit: "aabbccddeeff00112233445566778899aabbccddee")
        let session = try RepositorySession(location: location, storage: cli.root.appending(path: "session"),
            ledger: Ledger(), config: config, policy: policy, team: team,
            tracker: LocalTracker(project: "GH-266", store: nil),
            harnessBuild: HarnessBuild(commit: nil, modified: false))
        try await withHangGuard("record a completed Claude preview") {
            let human = Participant.human("Fixture owner")
            let ticket = try #require(await session.tracker.newTicket(
                title: "Preview Claude work", description: "Propose a leaf", acceptanceCriteria: ["Show the proposal"],
                blockedBy: [], by: human))
            await session.tracker.addLabel("harness:preview", to: ticket.key, by: human)
            var report = RoundReport()
            await session.reconciler.intakeSignals(&report, waitingForPreviews: true)
            let state = await session.ledger.workingState()
            let preview = try #require(state.previews[ticket.key], "\(report.actions)")
            try #require(preview.proposal.contains { $0.title == "Preview from claude" })
            let runs = await session.ledger.allRecords().compactMap { record -> RunID? in
                guard case .previewStarted(let key, _, let run) = record.event.kind, key == ticket.key else { return nil }
                return run
            }
            let run = try #require(runs.first)
            let parts = try #require(state.runConfigurations[run]?.parts)
            #expect(parts.agentRuntimeName == "claude-code")
            #expect(parts.agentRuntimeVersion == CLI.version)
            #expect(parts.model == CLI.reportedModel, "Record the model Claude reports, not the requested alias.")

            let calls = try cli.invocations(of: cli.claude)
            let successfulCall = try #require(calls.last)
            #expect(Self.option("--model", in: successfulCall) == "opus")
            if requestedEffort == .high {
                #expect(Self.option("--effort", in: successfulCall) == "high")
                #expect(parts.effort == "high")
            } else {
                #expect(Self.option("--effort", in: successfulCall) == nil)
                #expect(parts.effort == "default", "Do not record unsupported effort as applied.")
            }
        }
    }

    private static let copilotOnlyModel = "gpt-5.3-codex"

    private static var harness: HarnessSettings {
        var settings = HarnessSettings()
        settings.pipeline = .singleOwner
        settings.agentGuard = .off
        settings.offeredModels = [copilotOnlyModel]
        settings.models = AgentModels(decomposer: copilotOnlyModel, testAuthor: copilotOnlyModel,
                                      implementer: copilotOnlyModel)
        settings.review.offeredModels = ["gpt-5.2", copilotOnlyModel]
        return settings
    }

    private static func configJSON(runtime: String?, model: String? = nil) -> String {
        let runtimeEntry = runtime.map { #""runtime":"\#($0)""# }
        let modelEntry = model.map { #""models":{"decomposer":"\#($0)"}"# }
        let agents = [runtimeEntry, modelEntry].compactMap { $0 }.joined(separator: ",")
        return """
        {"test":{"command":"swift test","only":"--filter {suiteRegex}"},
         "leafTests":{"target":"FixtureTests","folder":"Tests/FixtureTests"},"agents":{\(agents)}}
        """
    }

    private static func resolve(_ config: RepoConfig, harness: HarnessSettings = Self.harness) -> EffectivePolicy {
        EffectivePolicy.resolve(harness: harness, repo: config, defaultBranch: "main")
    }

    private static func findings(_ json: String) -> [Finding] {
        let files = [
            RepoConfig.path: json, "Package.swift": #".testTarget(name: "FixtureTests")"#,
            "README.md": "# Fixture", "AGENTS.md": "Build and test with swift test.",
            "CONTRIBUTING.md": "## Definition of Done\nTests pass.", ".github/CODEOWNERS": "* @maintainer",
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "base", files: files.keys.sorted(), contents: files)
        return ReadinessRules.findings(for: snapshot, harness: harness, baseline:
            Baseline(commit: "base", passed: true, summary: "Passed", seconds: 0, log: nil))
    }

    private static func claudeTeam(_ cli: CLI) throws -> AgentTeam {
        let config = try RepoConfig.parse(configJSON(runtime: "claude-code")).config
        let team = try #require(RepositorySession.agentTeam(policy: resolve(config), locate: cli.locate),
                                "The repository session must build a Claude team when it is configured.")
        try #require(team.runtime?.name == "claude-code", "The effective runtime must not silently use Copilot.")
        return team
    }

    private static func message(_ finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ")
    }

    private static func hasLine(_ value: String, in text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == value.lowercased()
        }
    }

    private static func option(_ name: String, in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument == name, index + 1 < arguments.count { return arguments[index + 1] }
            if argument.hasPrefix(name + "=") { return String(argument.dropFirst(name.count + 1)) }
        }
        return nil
    }

    private static func deniedTools(in arguments: [String]) -> Set<String> {
        let options = ["--disallowedTools", "--disallowed-tools"]
        var tools: Set<String> = []
        for (index, argument) in arguments.enumerated() {
            for option in options {
                let values: [String]
                if argument == option {
                    values = Array(arguments.dropFirst(index + 1).prefix { !$0.hasPrefix("-") })
                } else if argument.hasPrefix(option + "=") {
                    values = [String(argument.dropFirst(option.count + 1))]
                } else { continue }
                tools.formUnion(values.flatMap { $0.split { $0.isWhitespace || $0 == "," }.map(String.init) })
            }
        }
        return tools
    }
}
