// Expected API: HarnessSettings.pipeline and Policy.pipeline use LeafPipeline. The Settings window
// uses PipelinePicker(settings:). ReadinessRules.assess(_:harness:baseline:) supplies the config,
// effective policy, and findings from repo JSON. PolicyPane renders the Pipeline row, its source, and any note.
// Diff review: SettingsView embeds the shared picker. Criterion 5 is documentation-only:
// AgentOS/HarnessApp/README.md and docs/real-repo-mode.md describe the setting, key, and precedence.

import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing
@testable import AgentOSAdapters

@Suite struct GH_216Tests {
    @Test
    func newAndLegacyHarnessSettingsDefaultToRelay() throws {
        #expect(HarnessSettings().pipeline == .relay)

        let legacy = Data(#"{"maxAttempts":7}"#.utf8)
        let restored = try JSONDecoder().decode(HarnessSettings.self, from: legacy)
        #expect(restored.pipeline == .relay)
        #expect(restored.maxAttempts == 7, "Loading legacy settings must preserve their saved values.")
    }

    @MainActor
    @Test
    func theSettingsPipelinePickerOffersRelayAndSingleOwner() throws {
        let picker = PipelinePicker(settings: .constant(HarnessSettings()))
        // A segmented style exposes the menu's choices without opening a popup in a hidden window.
        let choices = try RenderedUI.text(of: picker.pickerStyle(.segmented).fixedSize(),
                                          size: CGSize(width: 520, height: 100))
        #expect(RenderedUI.shows("relay", in: choices), "Missing relay choice:\n\(choices)")
        #expect(RenderedUI.shows("single-owner", in: choices), "Missing single-owner choice:\n\(choices)")
    }

    @MainActor
    @Test(arguments: [(LeafPipeline.relay, "relay"), (.singleOwner, "single-owner")])
    func theSettingsPickerShowsTheSavedPipeline(selection: (LeafPipeline, String)) throws {
        let (mode, label) = selection
        let saved = try JSONEncoder().encode(Self.settings(mode))
        let restored = try JSONDecoder().decode(HarnessSettings.self, from: saved)
        #expect(restored.pipeline == mode)

        let picker = PipelinePicker(settings: .constant(restored))
        let text = try RenderedUI.text(of: picker.fixedSize(), size: CGSize(width: 520, height: 100))
        #expect(RenderedUI.shows("Pipeline", in: text), "Missing the Pipeline picker label:\n\(text)")
        #expect(RenderedUI.shows(label, in: text), "Missing the saved selection \(label):\n\(text)")
    }

    @MainActor
    @Test(arguments: [false, true])
    func omittingTheRepoPipelineShowsTheHarnessChoiceInOnePolicyRow(hasAgentsSection: Bool) throws {
        let assessment = Self.assess(.singleOwner, hasAgentsSection: hasAgentsSection)

        try #require(assessment.config != nil, "The repo config should load without agents.pipeline.")
        #expect(assessment.policy.policy.pipeline == .singleOwner)
        #expect(Self.pipelineBlockers(in: assessment).isEmpty)
        try Self.expectPolicyRow(in: assessment.policy, value: "single-owner", source: .harness)
    }

    @MainActor
    @Test
    func repoRelayTightensSingleOwnerAndAppearsWithRepoSourceWithoutABlocker() throws {
        let assessment = Self.assess(.singleOwner, requested: "relay")

        #expect(assessment.policy.policy.pipeline == .relay)
        #expect(Self.pipelineBlockers(in: assessment).isEmpty)
        try Self.expectPolicyRow(in: assessment.policy, value: "relay", source: .repo)
    }

    @Test
    func repoSingleOwnerIsAcceptedWhenTheHarnessAllowsIt() {
        let assessment = Self.assess(.singleOwner, requested: "single-owner")

        #expect(assessment.policy.policy.pipeline == .singleOwner)
        #expect(Self.pipelineBlockers(in: assessment).isEmpty)
    }

    @MainActor
    @Test
    func repoSingleOwnerIsRefusedWithTwoWaysToFixItWhenTheHarnessRequiresRelay() throws {
        let assessment = Self.assess(.relay, requested: "single-owner")
        #expect(assessment.policy.policy.pipeline == .relay)
        let blocker = try #require(Self.pipelineBlockers(in: assessment).first,
                                   "Refusing agents.pipeline must block readiness.")
        let guidance = [blocker.detail, blocker.suggestion ?? ""].joined(separator: " ").lowercased()
        let words = Self.words(in: guidance)
        #expect(guidance.contains("agents.pipeline"), "The blocker must identify the config key to edit.")
        #expect(words.contains("relay") && !words.isDisjoint(with: ["set", "change", "use", "choose", "switch"]),
                "The blocker must tell the user to select relay: \(guidance)")
        #expect(!words.isDisjoint(with: ["remove", "omit", "delete"]),
                "The blocker must offer removing the key as an alternative: \(guidance)")

        try Self.expectPolicyRow(in: assessment.policy, value: "relay", source: .harness, refused: "single-owner")
    }

    @Test(arguments: [LeafPipeline.relay, .singleOwner])
    func anUnknownRepoPipelineListsBothKnownValuesAndKeepsTheRestOfTheConfig(harness: LeafPipeline) throws {
        let assessment = Self.assess(harness, requested: "unrecognized-mode")

        #expect(assessment.policy.policy.pipeline == harness)
        let blocker = try #require(Self.pipelineBlockers(in: assessment).first,
                                   "An unknown repo pipeline must block readiness.")
        let words = Self.words(in: Self.message(for: blocker))
        #expect(words.contains("relay") && words.contains("single-owner"),
                "The blocker must list both known values: \(Self.message(for: blocker))")

        let config = try #require(assessment.config, "An unknown pipeline must not discard the repo config.")
        #expect(config.test.command == "swift test")
        #expect(config.agents?.context == ["AGENTS.md"], "Other settings in agents must still load.")
    }

    private static func settings(_ pipeline: LeafPipeline) -> HarnessSettings {
        var settings = HarnessSettings()
        settings.pipeline = pipeline
        return settings
    }

    private static func assess(
        _ pipeline: LeafPipeline, requested: String? = nil, hasAgentsSection: Bool = true
    ) -> ReadinessRules.Assessment {
        let requestedField = requested.map { #","pipeline":"\#($0)""# } ?? ""
        let agents = hasAgentsSection ? #","agents":{"context":["AGENTS.md"]\#(requestedField)}"# : ""
        let config = #"{"test":{"command":"swift test"},"leafTests":{"target":"Checks","folder":"Tests/Checks"}\#(agents)}"#
        let contents = [
            RepoConfig.path: config,
            "Package.swift": #"let package = Package(targets: [.testTarget(name: "Checks")])"#,
            "AGENTS.md": "# Working on the example repo",
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "base", files: contents.keys.sorted(), contents: contents)
        return ReadinessRules.assess(snapshot, harness: Self.settings(pipeline), baseline: nil)
    }

    private static func message(for finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ").lowercased()
    }

    private static func words(in message: String) -> Set<Substring> {
        Set(message.split { !$0.isLetter && $0 != "-" })
    }

    private static func pipelineBlockers(in assessment: ReadinessRules.Assessment) -> [Finding] {
        assessment.findings.filter { $0.severity == .blocker && Self.message(for: $0).contains("pipeline") }
    }

    @MainActor
    private static func expectPolicyRow(
        in policy: EffectivePolicy, value: String, source: EffectiveSetting.Source, refused: String? = nil
    ) throws {
        let rows = policy.settings.filter { $0.name == "Pipeline" }
        try #require(rows.count == 1, "The Policy pane needs exactly one Pipeline row.")
        let row = try #require(rows.first)
        #expect(row.value == value)
        #expect(row.source == source)

        // Isolate the actual row so a different setting's source badge cannot satisfy the UI assertion.
        var isolated = policy
        isolated.settings = rows
        let model = HarnessViewModel()
        model.policy = isolated
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))
        #expect(RenderedUI.shows("Pipeline", in: text), "Missing Pipeline row:\n\(text)")
        #expect(RenderedUI.shows(value, in: text), "Missing effective pipeline \(value):\n\(text)")
        let badge = source.rawValue
        let standalone = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == badge
        }
        #expect(standalone || RenderedUI.shows("Pipeline " + badge, in: text),
                "Missing \(badge) source badge for Pipeline:\n\(text)")
        if let refused {
            #expect(RenderedUI.shows(refused, in: text) && RenderedUI.shows("refused", in: text),
                    "The Pipeline row should explain that the repo request for \(refused) was refused:\n\(text)")
        }
    }
}
