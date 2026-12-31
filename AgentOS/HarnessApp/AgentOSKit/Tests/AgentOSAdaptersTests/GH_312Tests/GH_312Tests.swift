// API: ReadinessRules assesses RepositorySnapshot with the selected runtime's version; the resulting
// readiness and effective policy feed PolicyPane through HarnessViewModel. RunConfigurationParts' Codable
// payload adds `network` ("none" or an array of hosts) and `shellNetworkEnforced` (Bool) for new agent runs.
// The fixtures set role limits through `agents.network` in both harness settings and repo JSON.
// Review-only AC4: docs/real-repo-mode.md Safety explains network policy, precedence and limits,
// and the readiness scan table lists agents.network.

@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_312Tests {
    @Test(arguments: Runtime.allCases, GuardScenario.allCases)
    func readinessWarnsOnlyWhenShellNetworkRulesAreNotEnforced(runtime: Runtime, scenario: GuardScenario) {
        let (snapshot, harness) = Self.snapshot(runtime: runtime, scenario: scenario)
        let findings = ReadinessRules.findings(for: snapshot, harness: harness).filter { $0.check == "agents.network" }

        if scenario == .enforced {
            #expect(findings.isEmpty)
        } else {
            guard !findings.isEmpty else {
                Issue.record("Missing agents.network warning for \(runtime) with \(scenario).")
                return
            }
            for finding in findings {
                #expect(finding.severity == .warning)
            }
            #expect(findings.contains { finding in
                let message = "\(finding.title)\n\(finding.detail)"
                return Self.saysShellRulesAreNotEnforced(message) && scenario.explainsCause(in: message, runtime: runtime)
            }, "Expected the warning to explain why shell network rules aren't enforced: \(findings)")
        }
    }

    @MainActor
    @Test(arguments: Runtime.allCases, GuardScenario.allCases)
    func policyPaneExplainsOnlyWhenShellNetworkRulesAreNotEnforced(runtime: Runtime, scenario: GuardScenario) throws {
        let (snapshot, harness) = Self.snapshot(runtime: runtime, scenario: scenario)
        let assessment = ReadinessRules.assess(snapshot, harness: harness, baseline: nil)
        let model = HarnessViewModel()
        model.policy = assessment.policy
        model.config = assessment.config
        model.readiness = ReadinessScan(branch: "main", commit: "fixture-commit", findings: assessment.findings)
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1160, height: 1600))
        try #require(RenderedUI.shows("Effective settings", in: text), "The actual Policy pane must render: \(text)")

        if scenario == .enforced {
            #expect(!Self.saysShellRulesAreNotEnforced(text), "Do not warn when the guard enforces: \(text)")
        } else {
            try #require(Self.saysShellRulesAreNotEnforced(text), "The pane must state that shell rules aren't enforced: \(text)")
            #expect(scenario.explainsCause(in: text, runtime: runtime), "The pane must explain the cause: \(text)")
        }
    }

    @Test(arguments: GuardScenario.allCases, [AgentRole.diagnoser, .decomposer])
    func runConfigurationRecordsTheEffectiveRoleNetworkAndActualEnforcement(
        scenario: GuardScenario, role: AgentRole
    ) async throws {
        let hosts = ["packages.example", "*.docs.example"]
        let run = try await Self.recordedConfiguration(scenario, diagnosisHosts: hosts, role: role)
        try Self.expectNetwork(run, hosts: role == .diagnoser ? hosts : ["breakdown.example"],
                               enforced: scenario == .enforced)
    }

    @Test
    func eitherNetworkSettingOrShellEnforcementChangesTheRunFingerprint() async throws {
        let hosts = ["packages.example"]
        let enforced = try await Self.recordedConfiguration(.enforced, diagnosisHosts: hosts)
        let noHosts = try await Self.recordedConfiguration(.enforced, diagnosisHosts: nil)
        let warned = try await Self.recordedConfiguration(.warn, diagnosisHosts: hosts)

        #expect(enforced.fingerprint != noHosts.fingerprint, "Removing the role's hosts must change the fingerprint.")
        #expect(enforced.fingerprint != warned.fingerprint, "Turning enforcement into warning-only must change the fingerprint.")
        for run in [enforced, noHosts, warned] {
            #expect(run.fingerprint == Hashing.sha256(Hashing.canonicalJSON(run.parts)))
        }
        try Self.expectNetwork(noHosts, hosts: nil, enforced: true)
    }

    @Test
    func aLedgerFromBeforeNetworkRecordingStillVerifiesAndReplays() async throws {
        let directory = try Self.fixtureDirectory()
        defer { Self.cleanUp(directory) }
        let url = directory.appending(path: "ledger.jsonl")
        try Self.preNetworkRecord.write(to: url, atomically: true, encoding: .utf8)

        let ledger = try Ledger(store: FileLedgerStore(fileURL: url))
        let verification = await ledger.verifyChain()
        try #require(verification.isIntact, "\(verification.problem?.reason ?? "")")
        let state = await ledger.workingState()
        let configuration = try #require(state.runConfigurations["before-217-build"])
        #expect(configuration.fingerprint == "a0167f0cffcd0404c52f1c173a9498cb53771c30f3729b2fedba62a17e886d11")
        #expect(configuration.parts.role == .implementer)
        #expect(configuration.parts.model == "fixture-model")
        #expect(configuration.parts.effort == "high")
        #expect(configuration.parts.agentRuntimeName == "copilot")
        #expect(configuration.parts.agentRuntimeVersion == "1.0.114")
        #expect(configuration.parts.pipelineVariant == "relay")
        #expect(configuration.parts.harnessBuild == HarnessBuild(commit: "197682a", modified: false))
        let policy = try JSONDecoder().decode([String: String].self, from: Data(configuration.parts.effectivePolicyJSON.utf8))
        #expect(policy["guesswork"] == "ask")
    }
}

private extension GH_312Tests {
    enum Runtime: String, CaseIterable {
        case copilot
        case claude = "claude-code"

        var oldVersion: String { "0.0.1" }
        var supportedVersion: String { self == .copilot ? "1.0.114" : "2.1.72" }
    }

    enum GuardScenario: String, CaseIterable {
        case enforced, warn, off, missingHooks

        var mode: AgentGuardMode {
            switch self {
            case .enforced, .missingHooks: .enforce
            case .warn: .warn
            case .off: .off
            }
        }

        func version(for runtime: Runtime) -> String {
            self == .missingHooks ? runtime.oldVersion : runtime.supportedVersion
        }

        func explainsCause(in message: String, runtime: Runtime) -> Bool {
            switch self {
            case .enforced: false
            case .warn:
                GH_312Tests.matches(#"\b(?:guard(?:\s+mode)?\s*(?:[:=]|is(?:\s+set\s+to)?|set\s+to|in)\s*[`"']?warn|warn[- ]only)\b"#,
                                    in: message)
            case .off:
                GH_312Tests.matches(#"\b(?:guard(?:\s+mode)?\s*(?:[:=]|is(?:\s+set\s+to|\s+turned)?|set\s+to|turned)\s*[`"']?(?:off|disabled)|disabled\s+guard)\b"#,
                                    in: message)
            case .missingHooks:
                GH_312Tests.matches(runtime == .copilot ? #"\bcopilot\b"# : #"\bclaude\b"#, in: message)
                    && GH_312Tests.matches(#"\bhooks?\b"#, in: message)
            }
        }
    }

    static func snapshot(runtime: Runtime, scenario: GuardScenario) -> (RepositorySnapshot, HarnessSettings) {
        let config = """
            {"test":{"command":"true"},"leafTests":{"target":"FixtureTests","folder":"Tests/FixtureTests"},
             "agents":{"runtime":"\(runtime.rawValue)","guard":"\(scenario.mode.rawValue)"}}
            """
        var snapshot = RepositorySnapshot(branch: "main", commit: "fixture-commit",
                                          files: [RepoConfig.path, "Package.swift"],
                                          contents: [RepoConfig.path: config, "Package.swift": ""])
        snapshot.copilotVersion = runtime == .copilot ? scenario.version(for: .copilot) : Runtime.copilot.oldVersion
        snapshot.claudeCode = .installed(
            version: runtime == .claude ? scenario.version(for: .claude) : Runtime.claude.oldVersion, signedIn: true)
        var harness = HarnessSettings()
        harness.agentGuard = .off
        return (snapshot, harness)
    }

    static func saysShellRulesAreNotEnforced(_ message: String) -> Bool {
        matches(#"\bshell\s+network\s+(?:rules\s+(?:(?:are\s+)?not|aren['’]t)\s+(?:being\s+)?enforced|(?:rule\s+)?enforcement\s+(?:is\s+)?(?:off|disabled))\b"#,
                in: message)
    }

    static func matches(_ pattern: String, in message: String) -> Bool {
        message.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func expectNetwork(_ run: RecordedRunConfiguration, hosts: [String]?, enforced: Bool) throws {
        let fields = try #require(JSONSerialization.jsonObject(with: Hashing.canonicalJSON(run.parts)) as? [String: Any])
        if let hosts {
            #expect((fields["network"] as? [String])?.sorted() == hosts.sorted(), "Record the role's allowed hosts.")
        } else {
            #expect(fields["network"] as? String == "none", "Record the role's explicit no-network policy.")
        }
        #expect(fields["shellNetworkEnforced"] as? Bool == enforced,
                "Record actual shell enforcement even when it is false.")
    }

    static func recordedConfiguration(_ scenario: GuardScenario, diagnosisHosts: [String]?,
                                      role: AgentRole = .diagnoser) async throws -> RecordedRunConfiguration {
        let directory = try Self.fixtureDirectory()
        defer { Self.cleanUp(directory) }
        // Keep preview's snapshot lookup out of the enclosing checkout.
        try "gitdir: unavailable\n".write(to: directory.appending(path: ".git"), atomically: true, encoding: .utf8)
        let settings = """
            {"agentGuard":"off","agents":{"network":{
              "diagnoser":["packages.example","*.docs.example","other.example"],
              "decomposer":["breakdown.example"]}}}
            """
        let harness = try JSONDecoder().decode(HarnessSettings.self, from: Data(settings.utf8))
        let network = if let diagnosisHosts {
            String(decoding: try JSONEncoder().encode(diagnosisHosts), as: UTF8.self)
        } else {
            #""none""#
        }
        let config = try RepoConfig.parse("""
            {"test":{"command":"true"},"leafTests":{"target":"FixtureTests","folder":"Tests/FixtureTests"},
             "agents":{"runtime":"claude-code","guard":"\(scenario.mode.rawValue)","network":{"diagnoser":\(network)}}}
            """).config
        let policy = EffectivePolicy.resolve(harness: harness, repo: config, defaultBranch: "main")
        let executable = directory.appending(path: "claude")
        let version = scenario.version(for: .claude)
        try """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
                printf '%s\\n' '\(version) (Claude Code)'
                exit 0
            fi
            printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"{\\"cause\\":\\"Fixture escalation\\",\\"nextStep\\":\\"Read the fixture escalation\\",\\"children\\":[{\\"title\\":\\"Fixture proposal\\",\\"acceptanceCriteria\\":[\\"Show the proposal\\"]}]}"}'
            """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let storage = directory.appending(path: "storage")
        let runtime = ClaudeCodeRuntime(executable: executable.path, environment: [:], guardStorage: storage,
                                       guardCommand: URL(fileURLWithPath: "/usr/bin/true"), now: { .now })
        let location = RepositoryLocation(root: directory, identity: "GH-312", branch: "main", commit: "fixture-commit")
        let store = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
        let session = try RepositorySession(
            location: location, storage: storage, ledger: Ledger(store: store), config: config, policy: policy,
            team: .claudeCode(runtime, policy: policy), tracker: LocalTracker(project: "GH-312", store: nil),
            harnessBuild: HarnessBuild(commit: nil, modified: false))

        return try await withHangGuard("recording \(role) through the fixture runtime") {
            let run = if role == .diagnoser {
                try await Self.diagnose(in: session)
            } else {
                try await Self.preview(in: session)
            }
            let reopened = try Ledger(store: store)
            let configuration = try #require(await reopened.workingState().runConfigurations[run])
            #expect(configuration.parts.role == role)
            #expect(configuration.parts.agentRuntimeVersion == version)
            return configuration
        }
    }

    static func diagnose(in session: RepositorySession) async throws -> RunID {
        let id: NodeID = "diagnosis"
        let spec = NodeSpec(id: id, parent: nil, kind: .leaf, title: "Diagnose a blocked run",
                            intent: "Explain the failure", acceptanceCriteria: ["Suggest the next step"])
        try FileManager.default.createDirectory(at: session.workspace.worktree(for: id), withIntermediateDirectories: true)
        try await session.ledger.append([
            LedgerEvent(node: id, by: .human("Fixture owner"), kind: .nodeCreated(spec: spec, ticket: id)),
            LedgerEvent(node: id, by: .reconciler, kind: .flagSet(.escalated, reason: "Fixture escalation")),
        ])
        let node = try #require(await session.ledger.workingState().nodes[id])
        _ = try await session.reconciler.diagnose(node)
        let records = await session.ledger.records(for: id)
        return try #require(records.compactMap { record -> RunID? in
            guard case .diagnosisRecorded(let run, let diagnosis) = record.event.kind,
                  diagnosis.nextStep == "Read the fixture escalation" else { return nil }
            return run
        }.first, "The fixture CLI must complete the diagnosis: \(records.map(\.event.kind.summary))")
    }

    static func preview(in session: RepositorySession) async throws -> RunID {
        let human = Participant.human("Fixture owner")
        let ticket = try #require(await session.tracker.newTicket(
            title: "Preview the work", description: "Propose a leaf", acceptanceCriteria: ["Show the proposal"],
            blockedBy: [], by: human))
        await session.tracker.addLabel("harness:preview", to: ticket.key, by: human)
        var report = RoundReport()
        await session.reconciler.intakeSignals(&report, waitingForPreviews: true)
        let preview = try #require(await session.ledger.workingState().previews[ticket.key], "\(report.actions)")
        try #require(preview.proposal.contains { $0.title == "Fixture proposal" },
                     "The fixture CLI must complete the preview: \(report.actions)")
        let records = await session.ledger.allRecords()
        return try #require(records.compactMap { record -> RunID? in
            guard case .previewStarted(_, _, let run) = record.event.kind else { return nil }
            return run
        }.first)
    }

    static func fixtureDirectory() throws -> URL {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = package.appending(path: ".build/GH312-fixtures/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func cleanUp(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Could not remove the GH-312 fixture: \(error)") }
    }

    // The second pre-network record from GH-217 needs its original predecessor to verify.
    static let preNetworkRecord = #"""
        {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"runConfigurationRecorded":{"fingerprint":"13b32170236f29b084d4c8e68f588ac1e73ffd54ad0314df3dbb87c852c76697","parts":{"agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114","effectivePolicyJSON":"{\"guesswork\":\"ask\"}","effort":"high","harnessBuild":{"commit":"197682a","modified":false},"model":"fixture-model","pipelineVariant":"relay","role":"testAuthor"},"run":"before-217-tests"}},"node":"legacy-leaf"},"hash":"4460f876deb030deb2a4ed13012d800e9a7ccfc66c3d6c05e244f7c74ba7cb89","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
        {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"runConfigurationRecorded":{"fingerprint":"a0167f0cffcd0404c52f1c173a9498cb53771c30f3729b2fedba62a17e886d11","parts":{"agentRuntimeName":"copilot","agentRuntimeVersion":"1.0.114","effectivePolicyJSON":"{\"guesswork\":\"ask\"}","effort":"high","harnessBuild":{"commit":"197682a","modified":false},"model":"fixture-model","pipelineVariant":"relay","role":"implementer"},"run":"before-217-build"}},"node":"legacy-leaf"},"hash":"feddb3e864aaacec75575377f04542f1d2174c381bcfa62f1dce14b9fe0acd65","position":1,"previousHash":"4460f876deb030deb2a4ed13012d800e9a7ccfc66c3d6c05e244f7c74ba7cb89"}
        """#
}
