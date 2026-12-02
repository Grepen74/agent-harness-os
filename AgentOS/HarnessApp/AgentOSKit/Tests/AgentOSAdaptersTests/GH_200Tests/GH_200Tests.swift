// Expected API: HarnessSettings.agentGuard and Policy.agentGuard are AgentGuardMode values.
// EffectivePolicy.resolve reads agents.guard from RepoConfig, reports refusals in problems,
// and supplies the Agent guard row rendered by PolicyPane. AgentGuardMode.apply(to:) takes
// the existing tool-neutral GuardDecision (allow, warn, or deny) and returns nil when disabled.

import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_200Tests {
    @Test
    func newAndOlderHarnessSettingsDefaultToEnforce() throws {
        let fresh = HarnessSettings()
        let older = try JSONDecoder().decode(HarnessSettings.self, from: Data(#"{"maxAttempts":7}"#.utf8))

        #expect(fresh.agentGuard == .enforce)
        #expect(older.agentGuard == .enforce)
        for harness in [fresh, older] {
            let effective = EffectivePolicy.resolve(harness: harness, repo: nil, defaultBranch: "main")
            #expect(effective.policy.agentGuard == .enforce)
        }
    }

    @Test(arguments: [
        (AgentGuardMode.off, AgentGuardMode.off),
        (.off, .warn),
        (.off, .enforce),
        (.warn, .warn),
        (.warn, .enforce),
        (.enforce, .enforce),
    ])
    func anEqualOrStricterRepoModeAppliesWithRepoSource(modes: (AgentGuardMode, AgentGuardMode)) throws {
        let (harness, requested) = modes
        let effective = try Self.resolve(harness, requested: requested.rawValue)

        #expect(effective.policy.agentGuard == requested)
        #expect(!effective.problems.contains(where: Self.isGuardProblem))
        let row = try Self.guardRow(in: effective)
        #expect(row.source == EffectiveSetting.Source.repo)
    }

    @Test(arguments: [
        (AgentGuardMode.warn, AgentGuardMode.off),
        (.enforce, .off),
        (.enforce, .warn),
    ])
    func aLooserRepoModeIsAConfigBlockerAndKeepsTheHarnessMode(modes: (AgentGuardMode, AgentGuardMode)) throws {
        let (harness, requested) = modes
        let effective = try Self.resolve(harness, requested: requested.rawValue)

        #expect(effective.policy.agentGuard == harness)
        let finding = try #require(effective.problems.first(where: Self.isGuardProblem))
        #expect(finding.severity == .blocker)
        #expect(Self.words(in: Self.message(for: finding)).contains(requested.rawValue))
        let row = try Self.guardRow(in: effective)
        #expect(row.source == EffectiveSetting.Source.harness)
    }

    @Test(arguments: [AgentGuardMode.off, .warn, .enforce])
    func anUnknownRepoModeListsTheKnownModesAndKeepsTheHarnessMode(harness: AgentGuardMode) throws {
        let effective = try Self.resolve(harness, requested: "audit-only")

        #expect(effective.policy.agentGuard == harness)
        let finding = try #require(effective.problems.first(where: Self.isGuardProblem))
        #expect(finding.severity == .blocker)
        let message = Self.message(for: finding)
        #expect(message.contains("audit-only"))
        let words = Self.words(in: message)
        for knownMode in ["off", "warn", "enforce"] {
            #expect(words.contains(knownMode), "The guard config problem should list \(knownMode): \(message)")
        }
        let row = try Self.guardRow(in: effective)
        #expect(row.source == EffectiveSetting.Source.harness)
    }

    @Test(arguments: [
        #"{"test":{"command":"swift test"}}"#,
        #"{"test":{"command":"swift test"},"agents":{"context":["README.md"]}}"#,
    ])
    func aRepoConfigWithoutAGuardModeStillDecodesAndInheritsTheHarnessMode(json: String) throws {
        let config = try RepoConfig.parse(json).config
        let effective = Self.resolve(.warn, repo: config)

        #expect(effective.policy.agentGuard == .warn)
        #expect(!effective.problems.contains(where: Self.isGuardProblem))
        let row = try Self.guardRow(in: effective)
        #expect(row.source == EffectiveSetting.Source.harness)
    }

    @Test(arguments: Self.decisions)
    func enforcePassesEveryGuardDecisionThroughUnchanged(decision: GuardDecision) {
        #expect(Self.matches(AgentGuardMode.enforce.apply(to: decision), decision))
    }

    @Test
    func warnChangesADenyToAWarningWithTheSameRuleAndReason() {
        let decision = GuardDecision.deny(rule: "protected-write", reason: "Write to your own report instead.")
        let expected = GuardDecision.warn(rule: "protected-write", reason: "Write to your own report instead.")

        #expect(Self.matches(AgentGuardMode.warn.apply(to: decision), expected))
    }

    @Test(arguments: [
        GuardDecision.allow,
        .warn(rule: "scope", reason: "This file is outside the predicted paths."),
    ])
    func warnKeepsAllowsAndExistingWarningsUnchanged(decision: GuardDecision) {
        #expect(Self.matches(AgentGuardMode.warn.apply(to: decision), decision))
    }

    @Test(arguments: Self.decisions)
    func offProducesNoGuardDecision(decision: GuardDecision) {
        #expect(AgentGuardMode.off.apply(to: decision) == nil)
    }

    @MainActor
    @Test(arguments: [
        (AgentGuardMode.off, nil as String?, "off", EffectiveSetting.Source.harness),
        (.enforce, nil, "enforce", .harness),
        (.off, "warn", "warn", .repo),
        (.warn, "enforce", "enforce", .repo),
    ])
    func thePolicyPaneShowsTheEffectiveGuardModeAndItsSource(
        example: (AgentGuardMode, String?, String, EffectiveSetting.Source)
    ) throws {
        let (harness, requested, value, source) = example
        let effective = try Self.resolve(harness, requested: requested)
        let row = try Self.guardRow(in: effective)
        try Self.expectPolicyRow(row, in: effective, value: value, source: source)
    }

    private static let decisions: [GuardDecision] = [
        .allow,
        .warn(rule: "scope", reason: "This file is outside the predicted paths."),
        .deny(rule: "protected-write", reason: "Write to your own report instead."),
    ]

    private static func matches(_ actual: GuardDecision?, _ expected: GuardDecision) -> Bool {
        switch (actual, expected) {
        case (.allow?, .allow):
            return true
        case (.warn(let actualRule, let actualReason)?, .warn(let rule, let reason)),
             (.deny(let actualRule, let actualReason)?, .deny(let rule, let reason)):
            return actualRule == rule && actualReason == reason
        default:
            return false
        }
    }

    private static func resolve(_ mode: AgentGuardMode, requested: String?) throws -> EffectivePolicy {
        let repo = try requested.map {
            try RepoConfig.parse(#"{"test":{"command":"swift test"},"agents":{"guard":"\#($0)"}}"#).config
        }
        return Self.resolve(mode, repo: repo)
    }

    private static func resolve(_ mode: AgentGuardMode, repo: RepoConfig?) -> EffectivePolicy {
        var harness = HarnessSettings()
        harness.agentGuard = mode
        return EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main")
    }

    private static func guardRow(in policy: EffectivePolicy) throws -> EffectiveSetting {
        try #require(policy.settings.first { $0.name == "Agent guard" }, "Missing Agent guard setting.")
    }

    private static func message(for finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ").lowercased()
    }

    private static func words(in message: String) -> Set<String> {
        Set(message.split(whereSeparator: { !$0.isLetter }).map(String.init))
    }

    private static func isGuardProblem(_ finding: Finding) -> Bool {
        finding.check == "config.policy" && Self.message(for: finding).contains("agents.guard")
    }

    @MainActor
    private static func expectPolicyRow(
        _ row: EffectiveSetting, in policy: EffectivePolicy, value: String, source: EffectiveSetting.Source
    ) throws {
        // Isolate the real row so another setting's source badge cannot satisfy the assertion.
        var isolated = policy
        isolated.settings = [row]
        let model = HarnessViewModel()
        model.policy = isolated
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))

        #expect(RenderedUI.shows(row.name, in: text), "Missing \(row.name) label:\n\(text)")
        #expect(RenderedUI.shows(value, in: text), "Missing effective mode \(value):\n\(text)")
        let sourceText = source.rawValue
        let standalone = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == sourceText
        }
        #expect(standalone || RenderedUI.shows(row.name + sourceText, in: text),
                "Missing \(sourceText) source badge for \(row.name):\n\(text)")
    }
}
