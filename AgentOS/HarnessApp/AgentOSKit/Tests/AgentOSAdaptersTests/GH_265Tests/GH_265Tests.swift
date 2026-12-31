// API: ClaudeCodeHookAdapter conforms to AgentToolHookAdapter. ClaudeCodeRuntime takes
// executable, environment, guardStorage, guardCommand and now like CopilotRuntime.
// AgentRuntimeRequest supplies the run's mode, role, scope, ID and log. The run's
// --settings JSON installs a PreToolUse command: agentos guard --tool claude-code --run <manifest>.
// All six criteria are observable through the adapters, CLI, filesystem or reconciler.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_265Tests {
    @Test("AC1: Claude's tool input becomes a tool-neutral call", arguments: Tool.allCases)
    private func translatesClaudeToolInput(_ tool: Tool) throws {
        let input = try tool.claudeInput(in: URL(filePath: "/fixture"), path: tool.path)
        #expect(try AgentOSAdapters.ClaudeCodeHookAdapter().toolCall(from: input) == tool.neutral(path: tool.path))
    }

    @Test("AC1 and AC2: Claude and Copilot apply the same rules, replies and hits",
          arguments: Sample.allCases, [AgentGuardMode.enforce, .warn])
    private func claudeAndCopilotAgreeOnDecisionsAndHits(_ sample: Sample, _ mode: AgentGuardMode) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let claude = fixture.manifest(id: "claude", mode: mode)
        let copilot = fixture.manifest(id: "copilot", mode: mode)
        let call = sample.tool.neutral(path: sample.path)
        let ruling = AgentGuardRule.evaluate(role: claude.role, scope: claude.scope, call: call)
        #expect(ruling.decision == sample.decision)
        let expected: AgentGuardDecision = mode == .warn && sample.decision == .deny ? .warn : sample.decision
        let claudeReply = try ClaudeReply(AgentGuardCommand.respond(
            to: sample.claudeInput(in: fixture.worktree), using: AgentOSAdapters.ClaudeCodeHookAdapter(), run: claude))
        let copilotReply = try CopilotReply(AgentGuardCommand.respond(
            to: sample.copilotInput(in: fixture.worktree), using: CopilotHookAdapter(), run: copilot))

        #expect((copilotReply.permissionDecision == "deny") == (expected == .deny))
        try Self.check(claudeReply, denied: expected == .deny, reason: ruling.reason)
        if expected == .deny { #expect(claudeReply.output?.permissionDecisionReason == copilotReply.permissionDecisionReason) }
        let claudeHits = try AgentGuardCommand.readHits(at: claude.hitRecord)
        let copilotHits = try AgentGuardCommand.readHits(at: copilot.hitRecord)
        #expect(claudeHits.map(\.decision) == (expected == .allow ? [] : [expected]))
        #expect(claudeHits == copilotHits)
    }

    @Test("AC3: the launched Claude hook answers stdin and records every hit live and in the ledger",
          arguments: [AgentGuardMode.enforce, .warn])
    private func launchedHookRecordsTheRunsHits(_ mode: AgentGuardMode) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = try Probe(in: fixture.root)
        let runtime = try fixture.runtime(executable: probe.executable)
        let (reconciler, ledger, spec) = try await fixture.readyReconciler(runtime: runtime, mode: mode)

        let (round, liveHits) = try await probe.observe {
            await reconciler.runRound(waitForAgents: true)
        } inspect: { launch in
            let hook = try fixture.guardHook(from: launch)
            let run = try hook.readManifest()
            #expect(run.mode == mode)
            #expect(run.role == .implementer)
            let activeRun = await ledger.workingState().nodes[spec.id]?.activeRun?.run
            #expect(activeRun == run.id)
            let liveLog = fixture.artifacts.appending(path: AgentLog.fileName(node: spec.id, run: run.id))
            let readHook = try fixture.guardHook(from: launch, for: .read)
            let allowed = try await fixture.invoke(readHook, input: Sample.lockedRead.claudeInput(in: fixture.worktree))
            try Self.check(ClaudeReply(allowed), denied: false)

            var hits: [GuardHit] = []
            for sample in [Sample.lockedWrite, .unpredictedWrite, .unpredictedWrite] {
                let ruling = AgentGuardRule.evaluate(role: run.role, scope: fixture.scope,
                                                     call: sample.tool.neutral(path: sample.path))
                let deny = mode == .enforce && sample.decision == .deny
                let reply = try await fixture.invoke(hook, input: sample.claudeInput(in: fixture.worktree))
                try Self.check(ClaudeReply(reply), denied: deny, reason: ruling.reason)
                hits.append(GuardHit(rule: try #require(ruling.rule), target: try #require(ruling.target),
                                     decision: deny ? .deny : .warn, reason: try #require(ruling.reason)))
            }
            let live = try String(contentsOf: liveLog, encoding: .utf8)
            for hit in Set(hits.map(\.target)).compactMap({ target in hits.first { $0.target == target } }) {
                let lines = live.split(separator: "\n").filter { line in
                    let decisionMatches = line.localizedCaseInsensitiveContains(hit.decision.rawValue)
                        || (hit.decision == .deny && line.localizedCaseInsensitiveContains("denied"))
                    return decisionMatches && line.contains(hit.rule) && line.contains(hit.target)
                }
                #expect(lines.count == hits.filter { $0 == hit }.count,
                        "Each \(hit.decision) for \(hit.target) must be visible before Claude exits.")
            }
            return (run.id, hits)
        }
        #expect(round.safeStop == nil)
        let recorded = await ledger.records(for: spec.id).compactMap { entry -> GuardHit? in
            guard case .guardHitRecorded(let run, let hit) = entry.event.kind else { return nil }
            #expect(run == liveHits.0)
            return hit
        }
        #expect(recorded.count == liveHits.1.count)
        for hit in liveHits.1 { #expect(recorded.filter { $0 == hit }.count == liveHits.1.filter { $0 == hit }.count) }
    }

    @Test("AC4: enabled modes launch with separate settings and guard scopes for each run",
          arguments: [AgentGuardMode.enforce, .warn])
    private func enabledGuardPassesRunSpecificSettings(_ mode: AgentGuardMode) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var settingsFiles: Set<URL> = []
        for id in ["first-claude-run", "second-claude-run"] {
            let probe = try Probe(in: fixture.root)
            let runtime = try fixture.runtime(executable: probe.executable)
            let (result, settings) = try await probe.observe {
                try await runtime.run(fixture.request(id: id, mode: mode))
            } inspect: { launch in
                for tool in Tool.allCases {
                    let run = try fixture.guardHook(from: launch, for: tool).readManifest()
                    #expect(run.id == id)
                    #expect(run.mode == mode)
                    #expect(run.scope.directory.standardizedFileURL.path == fixture.worktree.path)
                }
                return try fixture.guardHook(from: launch).settings
            }
            #expect(result.outcome == .finished)
            #expect(settingsFiles.insert(settings).inserted, "Each run must receive its own settings file.")
        }
    }

    @Test("AC4: disabling the guard omits PreToolUse hooks")
    private func guardOffOmitsPreToolUseHooks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = try Probe(in: fixture.root)
        let runtime = try fixture.runtime(executable: probe.executable)
        let (result, _) = try await probe.observe {
            try await runtime.run(fixture.request(id: "guard-off", mode: .off))
        } inspect: { launch in
            for path in launch.settingsValues {
                let url = URL(filePath: path, relativeTo: fixture.worktree)
                let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                #expect((settings["hooks"] as? [String: Any])?["PreToolUse"] == nil)
            }
        }
        #expect(result.outcome == .finished)
    }

    @Test("AC5: no settings are written into personal or worktree Claude configuration",
          arguments: [true, false])
    private func guardedRunPreservesClaudeConfiguration(_ existing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        if existing { try fixture.seedClaudeConfiguration() }
        let before = try fixture.claudeConfiguration()
        let probe = try Probe(in: fixture.root)
        let runtime = try fixture.runtime(executable: probe.executable)
        let (result, _) = try await probe.observe {
            try await runtime.run(fixture.request(id: "preserve-configuration", mode: .enforce))
        } inspect: { launch in
            #expect(launch.home == fixture.home.path, "The fake Claude must use the isolated test home.")
            _ = try fixture.guardHook(from: launch)
            #expect(try fixture.claudeConfiguration() == before)
        }
        #expect(result.outcome == .finished)
        #expect(try fixture.claudeConfiguration() == before)
    }

    @Test("AC6: an older Claude runs without hooks and Activity names the unsupported version")
    private func olderClaudeRunsUnguardedWithAnActivityNotice() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let version = "0.1.0"
        let probe = try Probe(in: fixture.root, version: version)
        let runtime = try fixture.runtime(executable: probe.executable)
        let (reconciler, ledger, spec) = try await fixture.readyReconciler(runtime: runtime, mode: .enforce)
        let (round, run) = try await probe.observe {
            await reconciler.runRound(waitForAgents: true)
        } inspect: { launch in
            for path in launch.settingsValues {
                let url = URL(filePath: path, relativeTo: fixture.worktree)
                let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                #expect((settings["hooks"] as? [String: Any])?["PreToolUse"] == nil)
            }
            return try #require(await ledger.workingState().nodes[spec.id]?.activeRun?.run)
        }
        #expect(round.safeStop == nil)
        #expect(await ledger.records(for: spec.id).contains {
            guard case .changeSubmitted(let id, _) = $0.event.kind else { return false }
            return id == run
        })
        #expect(round.actions.contains { action in
            let text = action.lowercased()
            return text.contains("guard") && text.contains("off") && text.contains("claude") && text.contains(version)
        }, "Activity must tell the operator that the guard is off for Claude Code \(version).")
    }

    @Test("Fixture: the probe sees real argv and the built agentos helper answers Copilot on stdin")
    private func fixturesObserveAnExistingProcessAndGuardCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = try Probe(in: fixture.root)
        let run = fixture.manifest(id: "fixture-control", mode: .enforce)
        let manifest = fixture.storage.appending(path: "fixture scope.json")
        try JSONEncoder().encode(run).write(to: manifest)
        let command = try fixture.guardCommand()
        let settings = fixture.storage.appending(path: "fixture settings.json")
        let hookCommand = "'\(command.path)' guard --tool claude-code --run '\(manifest.path)'"
        let json = ["hooks": ["PreToolUse": [["hooks": [["type": "command", "command": hookCommand]]]]]]
        try JSONSerialization.data(withJSONObject: json).write(to: settings)

        let (result, parsed) = try await probe.observe {
            try await ProcessRunner.run(probe.executable.path, ["--settings", settings.path, "-p", "fixture"],
                                        in: fixture.worktree, timeout: HangGuard.timeout,
                                        log: fixture.root.appending(path: "probe.log"), environment: fixture.environment)
        } inspect: { launch in
            #expect(launch.home == fixture.home.path)
            return try fixture.guardHook(from: launch).readManifest().id
        }
        #expect(result.status == 0)
        #expect(parsed == run.id)

        let input = try Sample.lockedWrite.copilotInput(in: fixture.worktree)
        let response = try await fixture.invokeGuard(
            command, arguments: ["guard", "--tool", "copilot", "--run", manifest.path], input: input)
        let reply = try CopilotReply(response)
        #expect(reply.permissionDecision == "deny")
        #expect(try AgentGuardCommand.readHits(at: run.hitRecord).map(\.decision) == [.deny])
    }

    @Test("Fixture: the reconciler gives the scripted process an active run and accepts its result")
    private func reconcilerFixtureWorksWithTheExistingRuntime() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = try Probe(in: fixture.root)
        let runtime = AgentOSAdapters.CopilotRuntime(executable: probe.executable.path, environment: fixture.environment,
            guardStorage: fixture.storage, guardCommand: try fixture.guardCommand(), now: { .now })
        let (reconciler, ledger, spec) = try await fixture.readyReconciler(runtime: runtime, mode: .off)
        let (round, run) = try await probe.observe {
            await reconciler.runRound(waitForAgents: true)
        } inspect: { launch in
            #expect(launch.home == fixture.home.path)
            return try #require(await ledger.workingState().nodes[spec.id]?.activeRun?.run)
        }
        #expect(round.safeStop == nil)
        #expect(await ledger.records(for: spec.id).contains {
            guard case .changeSubmitted(let id, _) = $0.event.kind else { return false }
            return id == run
        })
    }

    private static func check(_ reply: ClaudeReply, denied: Bool, reason: String? = nil) throws {
        if denied {
            let output = try #require(reply.output, "Claude needs hookSpecificOutput to refuse a tool call.")
            #expect(output.hookEventName == "PreToolUse")
            #expect(output.permissionDecision == "deny")
            let expected = try #require(reason)
            #expect(output.permissionDecisionReason == expected)
        } else {
            #expect(reply.output?.permissionDecision == nil || reply.output?.permissionDecision == "allow")
            #expect(reply.continues != false)
            #expect(reply.decision != "block")
        }
    }
}
