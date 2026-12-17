// API: RepoConfig.Agents.runtime preserves the optional configured string.
// EffectivePolicy.agentRuntime exposes the effective identifier, and the policy
// supplies a sourced row to PolicyPane. RepositorySession.agentTeam(executable:policy:)
// makes the role team for that effective runtime using the supplied CLI executable.
// Review-only AC5 (also GH-101 AC8): real-repo-mode.md documents agents.runtime, its
// Copilot default, and the blocker for unsupported values.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_230Tests {
    @Test(arguments: [ConfigCase.noAgents, .noRuntime, .explicitCopilot])
    func copilotIsAcceptedAndReadinessIsSilentAboutTheRuntime(_ scenario: ConfigCase) throws {
        let parsed = try RepoConfig.parse(Self.configJSON(scenario))
        #expect(parsed.config.agents?.runtime == scenario.requested)
        #expect(!parsed.unknownKeys.contains { $0.contains("runtime") })
        let policy = Self.resolve(parsed.config)
        #expect(policy.agentRuntime == "copilot")

        let findings = Self.findings(scenario)
        #expect(!findings.contains { $0.severity == .blocker }, "Config should load and be ready: \(findings)")
        #expect(!findings.contains(where: Self.isRuntimeFinding), "Copilot needs no runtime finding: \(findings)")
    }

    @Test(arguments: [ConfigCase.noAgents, .noRuntime, .explicitCopilot])
    func theConfiguredTeamRunsEveryAgentRoleWithCopilot(_ scenario: ConfigCase) async throws {
        let policy = Self.resolve(try RepoConfig.parse(Self.configJSON(scenario)).config, pipeline: .singleOwner)
        let probe = try CLIProbe()
        defer { probe.remove() }
        let team = try #require(RepositorySession.agentTeam(executable: probe.executable.path, policy: policy),
                                "The session should supply a team for \(scenario).")
        try await probe.expectAllRolesUseExecutable(team)
    }

    @Test(arguments: [ConfigCase.unknownRuntime, .emptyRuntime])
    func anUnsupportedRuntimeBlocksReadinessAndNamesTheAllowedChoice(_ scenario: ConfigCase) throws {
        let findings = Self.findings(scenario)
        let blocker = try #require(findings.first { $0.severity == .blocker && Self.isRuntimeFinding($0) },
                                   "Expected a blocker for agents.runtime, got: \(findings)")
        let message = Self.findingMessage(blocker)
        let requested = try #require(scenario.requested)
        if requested.isEmpty {
            #expect(message.contains("\"\"") || message.contains("''") || message.contains("``")
                    || message.localizedCaseInsensitiveContains("empty"),
                    "The blocker must identify the empty value: \(message)")
        } else {
            #expect(message.contains(requested), "The blocker must identify the rejected value: \(message)")
        }
        let namesAllowedValue = [blocker.title, blocker.detail, blocker.suggestion ?? ""].contains { part in
            part.range(of: #"\bcopilot\b"#, options: .regularExpression) != nil &&
                part.range(of: #"\b(allowed|supported|recognized|valid|known|expected|only|use|choose|set)\b"#,
                           options: [.regularExpression, .caseInsensitive]) != nil
        }
        #expect(namesAllowedValue,
                "The blocker must name copilot as the allowed value: \(message)")
        #expect(!ReadinessScan(branch: "main", commit: "base", findings: findings).isReady)
    }

    @MainActor
    @Test(arguments: [ConfigCase.noAgents, .noRuntime, .explicitCopilot, .unknownRuntime])
    func policyPaneShowsTheEffectiveRuntimeItsSourceAndAnyRefusal(_ scenario: ConfigCase) throws {
        let policy = Self.resolve(try RepoConfig.parse(Self.configJSON(scenario)).config)
        let row = try #require(policy.settings.first { $0.name == "Agent runtime" },
                               "Policy needs an Agent runtime row.")
        let source: EffectiveSetting.Source = scenario.requested == nil ? .harness : .repo
        #expect(row.value == "copilot")
        #expect(row.source == source)
        let text = try Self.renderPolicyRow(row, in: policy)
        Self.expectRenderedRow(name: "Agent runtime", value: "copilot", source: source.rawValue, in: text)

        if scenario == .unknownRuntime {
            let note = try #require(row.note, "Policy must say that the configured value was refused.")
            #expect(Self.explainsRefusal(note), "The note must explain the refusal: \(note)")
            #expect(RenderedUI.shows(note, in: text), "Missing refusal note in Policy:\n\(text)")
        } else {
            #expect(row.note.map(Self.explainsRefusal) != true, "Copilot must not appear refused.")
        }
    }

    enum ConfigCase: String, Sendable {
        case noAgents, noRuntime, explicitCopilot, unknownRuntime, emptyRuntime

        var requested: String? {
            switch self {
            case .noAgents, .noRuntime: nil
            case .explicitCopilot: "copilot"
            case .unknownRuntime: "nightjar-runtime"
            case .emptyRuntime: ""
            }
        }
    }

    private static func configJSON(_ scenario: ConfigCase) -> String {
        let agents: String
        if scenario == .noAgents {
            agents = ""
        } else if let value = scenario.requested {
            agents = #","agents":{"runtime":"\#(value)"}"#
        } else {
            agents = #","agents":{}"#
        }
        return """
        {"test":{"command":"swift test","only":"--filter {suiteRegex}"},
         "leafTests":{"target":"AcceptanceTests","folder":"Tests/Acceptance"}\(agents)}
        """
    }

    private static func resolve(_ config: RepoConfig, pipeline: AgentPipeline = .relay) -> EffectivePolicy {
        var harness = HarnessSettings()
        harness.pipeline = pipeline
        harness.agentGuard = .off
        return EffectivePolicy.resolve(harness: harness, repo: config, defaultBranch: "main")
    }

    private static func findings(_ scenario: ConfigCase) -> [Finding] {
        let files = [
            RepoConfig.path: Self.configJSON(scenario),
            "Package.swift": #".testTarget(name: "AcceptanceTests")"#,
            "README.md": "# Fixture",
            "AGENTS.md": "Build and test with swift test.",
            "CONTRIBUTING.md": "## Definition of Done\nTests pass.",
            ".github/CODEOWNERS": "* @maintainer",
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "base", files: files.keys.sorted(), contents: files)
        return ReadinessRules.findings(for: snapshot, baseline: Baseline(
            commit: "base", passed: true, summary: "Passed", seconds: 0, log: nil))
    }

    private static func findingMessage(_ finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ")
    }

    private static func isRuntimeFinding(_ finding: Finding) -> Bool {
        finding.check.localizedCaseInsensitiveContains("runtime") ||
            Self.findingMessage(finding).localizedCaseInsensitiveContains("runtime")
    }

    private static func explainsRefusal(_ text: String) -> Bool {
        ["invalid", "refus", "reject", "unsupported", "not supported", "unknown", "not allowed", "ignored"].contains {
            text.localizedCaseInsensitiveContains($0)
        }
    }

    @MainActor
    private static func renderPolicyRow(_ row: EffectiveSetting, in policy: EffectivePolicy) throws -> String {
        var policy = policy
        policy.settings = [row]
        let model = HarnessViewModel()
        model.policy = policy
        return try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))
    }

    @MainActor
    private static func expectRenderedRow(name: String, value: String, source: String, in text: String) {
        #expect(RenderedUI.shows(name, in: text), "Missing row label:\n\(text)")
        #expect(Self.hasLine(value, in: text), "Missing effective value:\n\(text)")
        #expect(Self.hasLine(source, in: text) || RenderedUI.shows(name + source, in: text),
                "Missing the row's source badge:\n\(text)")
    }

    private static func hasLine(_ value: String, in text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == value.lowercased()
        }
    }
}
