// API: RunConfigurationParts.agentEnvironmentAllowlist: [String]? records the effective
// sorted names and patterns; nil means the run predates this field. Readiness resolves
// agents.environment.allow (harness) and agents.environment.remove (repo) for the selected
// runtime. RepositorySession records that policy, and PolicyPane displays its settings.

@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_307Tests {
    @Test(arguments: [false, true])
    func aRunRecordsSortedNamesAndPatternsWithoutRecordingValues(repoRemovesName: Bool) async throws {
        let fixture = try Directory()
        defer { fixture.cleanUp() }
        let result = try await Self.run(in: fixture, name: "REPORT_MODE", value: "fixture-private-value-one",
                                        remove: repoRemovesName ? ["REPORT_MODE"] : [])

        for configuration in result.configurations {
            let allowed = configuration.parts.agentEnvironmentAllowlist
            #expect(allowed != nil, "Every snapshot of a new run's configuration must record its allowlist.")
            if let allowed {
                #expect(allowed == allowed.sorted())
                for name in ["PATH", "LC_*", "CLAUDE_CONFIG_DIR", "WRITER_*"] {
                    #expect(allowed.contains(name), "Missing allowed name or pattern: \(name)")
                }
                #expect(allowed.contains("REPORT_MODE") == !repoRemovesName)
                #expect(!allowed.contains("WRITER_THEME"), "Keep the pattern, not its matching variable names.")
                #expect(!allowed.contains("UNRELATED_CREDENTIAL"))
            }
        }
        for value in ["fixture-private-value-one", "fixture-private-writer-theme", "fixture-private-other-value"] {
            #expect(!result.ledgerText.contains(value), "Environment values must not be written to the ledger.")
        }
    }

    @Test func theFingerprintChangesForDifferentAllowedNamesButNotForDifferentValues() async throws {
        let fixture = try Directory()
        defer { fixture.cleanUp() }
        let first = try await Self.run(in: fixture, name: "REPORT_MODE", value: "fixture-private-value-one")
        let differentValue = try await Self.run(in: fixture, name: "REPORT_MODE", value: "fixture-private-value-two")
        let differentName = try await Self.run(in: fixture, name: "REPORT_STYLE", value: "fixture-private-value-one")

        let original = first.replayed
        #expect(original.fingerprint == differentValue.replayed.fingerprint)
        #expect(original.fingerprint != differentName.replayed.fingerprint)
        #expect(differentName.replayed.parts.agentEnvironmentAllowlist?.contains("REPORT_STYLE") == true)
        #expect(differentName.replayed.parts.agentEnvironmentAllowlist?.contains("REPORT_MODE") == false)
    }

    @Test func aPreChangeLedgerVerifiesAndReplaysWithoutAnAllowlist() async throws {
        let fixture = try Directory()
        defer { fixture.cleanUp() }
        let file = fixture.root.appending(path: "legacy-ledger.jsonl")
        try (Self.legacyLedger + "\n").write(to: file, atomically: true, encoding: .utf8)

        let ledger = try Ledger(store: FileLedgerStore(fileURL: file))
        let report = await ledger.verifyChain()
        #expect(report.isIntact, "\(String(describing: report.problem))")
        #expect(report.checked == 3)
        let configuration = try #require(await ledger.workingState().runConfigurations["legacy-run"])
        #expect(configuration.fingerprint == "0ebafcc163f1f448f9244d9ef04952779f91d10971b6cc4e38c2d778644d96fd")
        #expect(configuration.parts.model == "old-model")
        #expect(configuration.parts.agentEnvironmentAllowlist == nil, "Do not infer today's allowlist for an old run.")
    }

    @MainActor
    @Test(arguments: [false, true])
    func thePolicyPaneShowsAllowedNamesPatternsRuntimeNotesAndTheirSource(repoRemovesName: Bool) throws {
        let assessment = try Self.assess(name: "REPORT_MODE", remove: repoRemovesName ? ["REPORT_MODE"] : [])
        let policy = assessment.policy
        let model = HarnessViewModel()
        let runtimeRow = try #require(policy.settings.first { $0.name == "Agent runtime" })
        let runtimeText = try Self.render(runtimeRow, in: policy, model: model)
        try #require(RenderedUI.shows("Agent runtime", in: runtimeText), "Control: \(runtimeText)")
        try #require(RenderedUI.shows("claude-code", in: runtimeText), "Control: \(runtimeText)")

        let row = try #require(policy.settings.first { $0.name == "Agent environment" })
        let source: EffectiveSetting.Source = repoRemovesName ? .repo : .harness
        #expect(row.source == source)
        let note = try #require(row.note)
        #expect(note.contains("CLAUDE_CONFIG_DIR"))
        #expect(!note.contains("COPILOT_HOME"), "The note describes the selected runtime, not a different one.")
        #expect(row.value.contains("REPORT_MODE") == !repoRemovesName)

        let text = try Self.render(row, in: policy, model: model)
        for expected in ["Agent environment", "PATH", "LC_*", "WRITER_*", "CLAUDE_CONFIG_DIR"] {
            #expect(RenderedUI.shows(expected, in: text), "Missing \(expected) in Policy:\n\(text)")
        }
        #expect(RenderedUI.shows(note, in: text), "Missing the runtime declaration note in Policy:\n\(text)")
        #expect(RenderedUI.shows("REPORT_MODE", in: text) == !repoRemovesName)
        #expect(text.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == source.rawValue } ||
            RenderedUI.shows(row.name + source.rawValue, in: text), "Missing row source in Policy:\n\(text)")
    }

    @MainActor
    private static func render(_ row: EffectiveSetting, in policy: EffectivePolicy, model: HarnessViewModel) throws -> String {
        var policy = policy
        policy.settings = [row]
        model.policy = policy
        return try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1_100, height: 360))
    }

    private static func assess(name: String, remove: [String] = []) throws -> ReadinessRules.Assessment {
        let harnessJSON = Data(#"{"agentGuard":"off","agents":{"environment":{"allow":["WRITER_*","\#(name)"]}}}"#.utf8)
        let harness = try JSONDecoder().decode(HarnessSettings.self, from: harnessJSON)
        let removals = String(decoding: try JSONEncoder().encode(remove), as: UTF8.self)
        let config = """
        {
          "test": {"command":"true"},
          "leafTests": {"target":"FixtureTests","folder":"Tests/FixtureTests"},
          "agents": {"runtime":"claude-code","environment":{"remove":\(removals)}}
        }
        """
        let snapshot = RepositorySnapshot(branch: "main", commit: "aabbccddeeff", files: [RepoConfig.path],
                                          contents: [RepoConfig.path: config])
        return ReadinessRules.assess(snapshot, harness: harness, baseline: nil)
    }

    private struct RunResult {
        let configurations: [RecordedRunConfiguration]
        let replayed: RecordedRunConfiguration
        let ledgerText: String
    }

    private static func run(in fixture: Directory, name: String, value: String, remove: [String] = []) async throws -> RunResult {
        let assessment = try Self.assess(name: name, remove: remove)
        let config = try #require(assessment.config, "The run fixture's repo config must parse.")
        let storage = fixture.root.appending(path: UUID().uuidString)
        let script = try fixture.claude()
        let runtime = ClaudeCodeRuntime(
            executable: script.path,
            environment: [name: value, "WRITER_THEME": "fixture-private-writer-theme",
                          "UNRELATED_CREDENTIAL": "fixture-private-other-value"],
            guardStorage: storage, guardCommand: script, now: { .now })
        let team = AgentTeam.claudeCode(runtime, policy: assessment.policy)
        let file = storage.appending(path: "ledger.jsonl")
        let store = FileLedgerStore(fileURL: file)
        let session = try RepositorySession(
            location: RepositoryLocation(root: fixture.root, identity: "GH-307", branch: "main", commit: "aabbccddeeff"),
            storage: storage, ledger: Ledger(store: store), config: config, policy: assessment.policy, team: team,
            tracker: LocalTracker(project: "GH-307", store: nil),
            harnessBuild: HarnessBuild(commit: nil, modified: false))
        let leaf = NodeSpec(id: "fixture-leaf", kind: .leaf, title: "Diagnose a fixture escalation",
                            intent: "Explain the fixture failure", acceptanceCriteria: ["Suggest a next step"])
        try FileManager.default.createDirectory(at: session.workspace.worktree(for: leaf.id),
                                                withIntermediateDirectories: true)
        try await session.ledger.append([
            LedgerEvent(node: leaf.id, by: .human("Fixture owner"), kind: .nodeCreated(spec: leaf, ticket: "fixture")),
            LedgerEvent(node: leaf.id, by: .reconciler, kind: .flagSet(.escalated, reason: "Fixture escalation")),
        ])

        try await withHangGuard("finish the fixture diagnosis") {
            let node = try #require(await session.ledger.workingState().nodes[leaf.id])
            _ = try await session.reconciler.diagnose(node)
        }

        let records = await session.ledger.records(for: leaf.id)
        let run = try #require(records.compactMap { record -> RunID? in
            guard case .diagnosisRecorded(let run, let diagnosis) = record.event.kind,
                  diagnosis.nextStep == "Inspect the fixture output." else { return nil }
            return run
        }.first, "The diagnosis must come from the local fixture runtime.")
        let configurations = records.compactMap { record -> RecordedRunConfiguration? in
            guard case .runConfigurationRecorded(let id, let fingerprint, let parts) = record.event.kind,
                  id == run else { return nil }
            return RecordedRunConfiguration(fingerprint: fingerprint, parts: parts)
        }
        try #require(!configurations.isEmpty, "The diagnosed run must have a recorded configuration.")
        let reopened = try Ledger(store: store)
        try #require(await reopened.verifyChain().isIntact)
        let replayed = try #require(await reopened.workingState().runConfiguration(for: run, on: leaf.id))
        try #require(replayed.parts.model == "claude-fixture-sonnet", "The fixture must record the actual runtime model.")
        return RunResult(configurations: configurations, replayed: replayed,
                         ledgerText: try String(contentsOf: file, encoding: .utf8))
    }

    private struct Directory {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "gh307-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func claude() throws -> URL {
            let executable = root.appending(path: "claude")
            let contents = #"""
                #!/bin/sh
                if [ "${1-}" = "--version" ]; then
                    printf '%s\n' '2.1.50 (Claude Code)'
                    exit 0
                fi
                /bin/cat <<'RESULT'
                {"type":"result","subtype":"success","is_error":false,"result":"{\"cause\":\"The fixture stopped.\",\"nextStep\":\"Inspect the fixture output.\"}","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"modelUsage":{"claude-fixture-sonnet":{"inputTokens":1,"outputTokens":1,"costUSD":0}}}
                RESULT
                """#
            try contents.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            return executable
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not clean up the GH-307 fixture: \(error)") }
        }
    }

    // Keep the original hash links, rather than deriving them from the current encoder.
    private static let legacyLedger = """
        {"event":{"at":"2026-01-02T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"runStarted":{"role":"diagnoser","run":"legacy-run"}}},"hash":"80096d4d7824e6e377f7d252e11727007069786e947c149839d09461f6b57553","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
        {"event":{"at":"2026-01-02T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"runConfigurationRecorded":{"fingerprint":"0ebafcc163f1f448f9244d9ef04952779f91d10971b6cc4e38c2d778644d96fd","parts":{"agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114","effectivePolicyJSON":"{}","effort":"low","harnessBuild":{"modified":false},"model":"old-model","pipelineVariant":"relay","role":"diagnoser"},"run":"legacy-run"}}},"hash":"e706b0f1aac7e8c489ba2347b0b98203cd991b1719a595fe46a41c0ade4e7c05","position":1,"previousHash":"80096d4d7824e6e377f7d252e11727007069786e947c149839d09461f6b57553"}
        {"event":{"at":"2026-01-02T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000003","kind":{"runFinished":{"outcome":"diagnosed","run":"legacy-run"}}},"hash":"d5d1c4784da7e619797e9760a7cd4224a1ba15757b8002af061b287e25a4f299","position":2,"previousHash":"e706b0f1aac7e8c489ba2347b0b98203cd991b1719a595fe46a41c0ade4e7c05"}
        """
}
