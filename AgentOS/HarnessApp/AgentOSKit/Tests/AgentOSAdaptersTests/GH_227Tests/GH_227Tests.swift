// API: AgentOSCore.AgentRuntime.run(_:) takes an AgentRuntimeRequest, including neutral
// AgentRuntimeGuardRules (mode, role, and AgentWriteScope), and returns AgentRuntimeResult
// with the outcome, output, optional RunUsage, effective model/effort, and runtime identity.
// CopilotRuntime accepts an injected executable, guard helper/storage, environment, and
// monotonic now for deadline testing. AgentOSTestSupport.FakeAgentRuntime scripts results
// and exposes received requests. Review-only: AC2's absence of Copilot flags, model names,
// credit-only types, and hook formats from the core declarations (and parent AC3's layering).

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

@Suite struct GH_227Tests {
    @Test("AC1, AC2, AC9: a neutral runtime records requests and returns scripted results with either usage unit")
    func fakeRuntimeRecordsRequestsAndReturnsScriptedResults() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let first = files.request(prompt: "Summarize this change", model: "alternate-model", fallbackModels: ["backup", nil],
                                  effort: .high, fallbackEfforts: [.low, nil], silent: false)
        let second = files.request(prompt: "Review this change", silent: true)
        let tokenUsage = RunUsage(costs: [.usd: 0.125], inputTokens: 321, outputTokens: 45)
        let creditUsage = RunUsage(costs: [.aiCredits: 1.5])
        let fake = AgentOSTestSupport.FakeAgentRuntime(results: [
            AgentRuntimeResult(outcome: .finished, output: "Summary", usage: tokenUsage, model: "backup",
                               effort: .low, runtimeName: "alternate", runtimeVersion: "2.3.4"),
            AgentRuntimeResult(outcome: .failed("Review could not finish"), output: "Review could not finish", usage: creditUsage, model: nil,
                               effort: nil, runtimeName: "fixture", runtimeVersion: "5.0.0"),
        ])
        let runtime: any AgentRuntime = fake

        let summary = try await runtime.run(first)
        #expect(summary.outcome == .finished)
        #expect(summary.output == "Summary")
        #expect(summary.usage == tokenUsage)
        #expect(summary.model == "backup")
        #expect(summary.effort == .low)
        #expect(summary.runtimeName == "alternate")
        #expect(summary.runtimeVersion == "2.3.4")
        let review = try await runtime.run(second)
        #expect(review.outcome == .failed("Review could not finish"))
        #expect(review.output == "Review could not finish")
        #expect(review.usage == creditUsage)
        #expect(review.model == nil)
        #expect(review.effort == nil)
        #expect(review.runtimeName == "fixture")
        #expect(review.runtimeVersion == "5.0.0")

        let recorded = await fake.requests
        try #require(recorded.map(\.prompt) == [first.prompt, second.prompt])
        let request = recorded[0]
        #expect(request.workingDirectory == first.workingDirectory)
        #expect(request.extraReadableDirectories == first.extraReadableDirectories)
        #expect(request.model == first.model)
        #expect(request.fallbackModels == first.fallbackModels)
        #expect(request.effort == first.effort)
        #expect(request.fallbackEfforts == first.fallbackEfforts)
        #expect(request.deniedTools == first.deniedTools)
        #expect(request.protectedPaths == first.protectedPaths)
        #expect(request.guardRules.mode == first.guardRules.mode)
        #expect(request.guardRules.role == first.guardRules.role)
        #expect(request.guardRules.scope.recordedTestFiles == first.guardRules.scope.recordedTestFiles)
        #expect(request.guardRules.scope.testsLocked)
        #expect(request.timeout == first.timeout)
        #expect(request.log == first.log)
        #expect(!request.silent)
        #expect(recorded[1].silent)
    }

    @Test("AC3: Copilot receives the prompt, directory, permission patterns and selected options", arguments: [true, false])
    func copilotLaunchesWithTheRequestedArguments(silent: Bool) async throws {
        let files = try Fixture(script: "echo 'final response from fake Copilot'")
        defer { files.remove() }
        let runtime: any AgentRuntime = try files.runtime()
        let request = files.request(prompt: "A prompt with 'quotes'\nand multiple lines",
                                    model: silent ? "chosen-model" : nil, effort: silent ? .high : nil, silent: silent)

        let result = try await runtime.run(request)

        try #require(result.outcome == .finished, "Copilot did not finish: \(result.output)")
        #expect(result.output.contains("final response from fake Copilot"))
        #expect(result.usage == nil)
        let argv = try files.arguments()
        #expect(Fixture.values(for: "-p", in: argv) == [request.prompt])
        #expect(Fixture.values(for: "-C", in: argv) == [files.worktree.path])
        let cwd = try files.text("cwd").trimmingCharacters(in: .newlines)
        var actualDirectory = stat()
        var requestedDirectory = stat()
        try #require(stat(cwd, &actualDirectory) == 0, "Could not read directory identity for \(cwd)")
        try #require(stat(files.worktree.path, &requestedDirectory) == 0, "Could not read requested directory identity")
        #expect(actualDirectory.st_dev == requestedDirectory.st_dev && actualDirectory.st_ino == requestedDirectory.st_ino,
                "Copilot started in \(cwd) instead of \(files.worktree.path)")
        #expect(argv.contains("--allow-all-tools"))
        #expect(argv.contains("--disable-builtin-mcps"))
        #expect(argv.contains("-s") == silent)
        #expect(Fixture.values(for: "--add-dir", in: argv).sorted() == request.extraReadableDirectories.map(\.path).sorted())
        let denials = Fixture.values(for: "--deny-tool", in: argv)
        let expected = ["npm install", "npm i", "yarn add", "pnpm add", "pip install", "pip3 install",
                        "gem install", "brew install", "git push"].map { "shell(\($0))" } + ["write(.env)"]
        #expect(!denials.contains("shell(curl)"))
        #expect(!denials.contains("shell(wget)"))
        for pattern in expected {
            #expect(denials.filter { $0 == pattern }.count == 1, "Missing or duplicated denial: \(pattern)")
        }
        #expect(Fixture.values(for: "--model", in: argv) == (silent ? ["chosen-model"] : []))
        #expect(Fixture.values(for: "--reasoning-effort", in: argv) == (silent ? ["high"] : []))
    }

    @Test("AC4, AC5, AC7: ordered fallbacks reach the available model at default effort, with all reported credits")
    func fallbacksReportWhatRanAndSumUsage() async throws {
        let files = try Fixture(script: """
            case "$model/$effort" in
              gone/*|also-gone/*)
                echo 'AI Credits 0.25 (1s)' >&2
                printf 'Execution failed: Model "%s" is not available.\\n' "$model" >&2
                exit 1 ;;
              available/high)
                echo 'AI Credits 0.5 (1s)' >&2
                echo "Execution failed: Reasoning effort 'high' is not supported for model 'available'." >&2
                exit 1 ;;
              available/default)
                echo 'answer after fallback'
                echo 'AI Credits 1.25 (1s)' >&2 ;;
              *) exit 2 ;;
            esac
            """)
        defer { files.remove() }

        let result = try await files.runtime().run(files.request(
            model: "gone", fallbackModels: ["also-gone", "available", "not-needed"], effort: .high, fallbackEfforts: []))

        try #require(result.outcome == .finished, "Copilot did not finish after fallback: \(result.output)")
        #expect(result.output.contains("answer after fallback"))
        #expect(result.model == "available")
        #expect(result.effort == nil)
        #expect(result.usage?.costs[.aiCredits] == 2.25)
        let attempts = try files.attempts()
        #expect(attempts.map { String($0.prefix(while: { $0 != "/" })) } == ["gone", "also-gone", "available", "available"])
        #expect(Array(attempts.suffix(2)) == ["available/high", "available/default"])
        let log = try String(contentsOf: files.log, encoding: .utf8)
        #expect(log.contains("answer after fallback"))
    }

    @Test("AC4, AC7: a fallback cannot start after the first attempt spends the run's timeout")
    func fallbacksShareTheOriginalDeadline() async throws {
        let files = try Fixture(script: """
            if [ "$model" = gone ]; then
              : > "$here/spent-budget"
              echo 'Execution failed: Model "gone" is not available.' >&2
              exit 1
            fi
            echo 'fallback launched with a renewed budget'
            """)
        defer { files.remove() }
        let start = ContinuousClock.now
        let budget = HangGuard.timeout
        let marker = files.root.appending(path: "spent-budget").path
        let runtime = try files.runtime(now: {
            FileManager.default.fileExists(atPath: marker) ? start + budget : start
        })

        let result = try await runtime.run(files.request(model: "gone", fallbackModels: ["available"], timeout: budget))

        guard case .timedOut = result.outcome else {
            Issue.record("The original timeout was exhausted before fallback: \(result.output)")
            return
        }
        #expect(try files.attempts() == ["gone/default"])
    }

    @Test("AC5, AC7: unsuccessful Copilot runs distinguish timeout from exit failure and do not invent usage",
          arguments: [false, true])
    func unsuccessfulRunHasTheRightOutcomeAndNoUsage(timeout: Bool) async throws {
        let files = try Fixture(script: timeout
            ? #"IFS= read -r line < "$here/release""#
            : "echo 'CLI refused to finish' >&2\nexit 7")
        defer { files.remove() }
        let runtime = try files.runtime()
        let result = try await runtime.run(files.request(timeout: timeout ? .seconds(2) : HangGuard.timeout))
        switch (timeout, result.outcome) {
        case (true, .timedOut), (false, .failed): break
        default: Issue.record("Unexpected outcome: \(result.outcome)")
        }
        #expect(result.usage == nil)
        if !timeout {
            #expect(try String(contentsOf: files.log, encoding: .utf8).contains("CLI refused to finish"))
        }
    }

    @Test("AC6: each run attaches a scoped preToolUse hook without changing personal settings or the worktree")
    func guardUsesThisRunsRulesWithoutChangingHomeOrWorktree() async throws {
        let files = try Fixture(script: Fixture.waitForRelease)
        defer { files.remove() }
        let runtime = try files.runtime()

        let first = try await Self.checkGuard(runtime, in: files, locked: true)
        let second = try await Self.checkGuard(runtime, in: files, locked: false)
        #expect(first != second, "Even on the same runtime and in the same directory, each run needs its own hook.")
    }

    private static func checkGuard(_ runtime: any AgentRuntime, in files: Fixture, locked: Bool) async throws -> URL {
        let homeBefore = try files.contents(of: files.home)
        let worktreeBefore = try files.contents(of: files.worktree)
        let request = files.request(testsLocked: locked)
        let (plugin, result) = try await files.observe { try await runtime.run(request) } inspect: {
            let hook = try files.hook()
            let reply = try await files.invoke(hook)
            #expect((reply.permissionDecision ?? "allow") == (locked ? "deny" : "allow"))
            if locked { #expect(reply.permissionDecisionReason?.localizedCaseInsensitiveContains("locked") == true) }
            #expect(try files.contents(of: files.home) == homeBefore)
            #expect(try files.contents(of: files.worktree) == worktreeBefore)
            return hook.plugin
        }
        #expect(result.outcome == .finished)
        #expect(try files.contents(of: files.home) == homeBefore)
        #expect(try files.contents(of: files.worktree) == worktreeBefore)
        return plugin
    }

    @Test("AC8: identity uses copilot --version or unknown when the CLI cannot report it", arguments: [true, false])
    func reportsCopilotIdentity(readableVersion: Bool) async throws {
        let files = try Fixture(versionScript: readableVersion ? "echo 'GitHub Copilot CLI 1.42.7'" : "exit 1")
        defer { files.remove() }

        let result = try await files.runtime().run(files.request())

        #expect(result.outcome == .finished)
        #expect(result.runtimeName == "copilot")
        #expect(result.runtimeVersion == (readableVersion ? "1.42.7" : "unknown"))
        #expect(FileManager.default.fileExists(atPath: files.root.appending(path: "version-queried").path))
    }

    @Test("Fixture probe: the existing Copilot CLI can be observed and the configured hook answers a locked edit")
    func fixtureWorksAgainstTheExistingCopilotCLI() async throws {
        let files = try Fixture(script: Fixture.waitForRelease)
        defer { files.remove() }
        var cli = CopilotCLI(executable: files.executable.path, timeout: HangGuard.timeout)
        cli.agentGuard = try files.guardConfiguration()
        cli.environment["COPILOT_HOME"] = files.home.path
        cli.cliSettings = files.home.appending(path: "settings.json")
        let configured = cli
        let (_, output) = try await files.observe {
            try await files.runLegacyCLI(configured)
        } inspect: {
            #expect(Fixture.values(for: "-p", in: try files.arguments()) == ["fixture probe"])
            let reply = try await files.invoke(files.hook())
            #expect(reply.permissionDecision == "deny")
        }
        #expect(output.contains("fixture released"))
    }
}
