// Expected API: repo JSON accepts tiers.pipeline. EffectivePolicy resolves it into
// Policy.pipeline(for: LeafTier?) and supplies tier rows and blocker guidance to PolicyPane.
// The reconciler reads the leaf's leafTierRecorded ledger event and records RunConfigurationParts.tier
// (optional LeafTier) and pipelineVariant for every run on that leaf, including its reviews.
// Criterion 6 is diff-only: docs/real-repo-mode.md covers tiers.pipeline, the relay default,
// the harness limit, and the tier in run configuration.

import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing
@testable import AgentOSAdapters

@Suite struct GH_237Tests {
    @Test
    func eachLeafFollowsItsOwnMappingAndAnUntieredLeafInheritsAgentsPipeline() async throws {
        let assessment = Self.assess(harness: .singleOwner, global: .singleOwner,
                                     mapping: #"{"low":"single-owner","medium":"relay"}"#)
        try #require(assessment.config != nil)
        #expect(Self.tierBlockers(in: assessment).isEmpty)
        let fixture = try Fixture(policy: assessment.policy.policy)
        defer { fixture.cleanUp() }

        let leaves: [(LeafTier?, LeafPipeline)] = [
            (.low, .singleOwner), (.medium, .relay), (.high, .relay), (nil, .singleOwner),
        ]
        let nodes = try await Self.seed(leaves, in: fixture)
        try await fixture.advanceUntilIdle()

        for (node, _, expected) in nodes {
            let flow = await fixture.flow(for: node)
            #expect(flow.writers == Self.writers(for: expected), "Incorrect writers for \(node)")
            #expect(flow.status == "Done", "\(node) must land with its selected pipeline")
        }
    }

    @Test(arguments: [LeafTier.low, .medium, .high])
    func anyTierCanExplicitlyChooseSingleOwnerWhenAllowed(tier: LeafTier) throws {
        let assessment = Self.assess(harness: .singleOwner, mapping: #"{"\#(tier.rawValue)":"single-owner"}"#)
        try #require(assessment.config != nil)
        #expect(Self.tierBlockers(in: assessment).isEmpty)
        #expect(assessment.policy.policy.pipeline(for: tier) == .singleOwner)
        for omitted in [LeafTier.low, .medium, .high] where omitted != tier {
            #expect(assessment.policy.policy.pipeline(for: omitted) == .relay)
        }
    }

    @Test(arguments: [nil, LeafPipeline.relay] as [LeafPipeline?])
    func floorsWithoutTierPipelineKeepTheGlobalPipeline(global: LeafPipeline?) async throws {
        let assessment = Self.assess(harness: .singleOwner, global: global, floors: Self.sampleFloors)
        try #require(assessment.config?.tiers?.floors?["Docs/**"] == "medium")
        let expected = global ?? .singleOwner
        let fixture = try Fixture(policy: assessment.policy.policy)
        defer { fixture.cleanUp() }

        let parent = try await fixture.addRequirement()
        let node = try await fixture.addLeaf(parent: parent, tier: .low, build: true)
        try await fixture.advanceUntilIdle()

        let flow = await fixture.flow(for: node)
        #expect(flow.writers == Self.writers(for: expected), "Without tiers.pipeline, the low tier must inherit \(expected.rawValue).")
        #expect(flow.status == "Done")
    }

    @MainActor
    @Test
    func floorsWithoutTierPipelineDoNotShowARelayDefault() throws {
        let assessment = Self.assess(harness: .singleOwner, floors: Self.sampleFloors)
        try #require(assessment.config?.tiers?.floors?["Docs/**"] == "medium")
        var policy = assessment.policy
        policy.settings = policy.settings.filter { Self.words(in: $0.name).contains("pipeline") }
        #expect(!policy.settings.contains { $0.value == LeafPipeline.relay.rawValue })

        let model = HarnessViewModel()
        model.policy = policy
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 600))
        try #require(RenderedUI.shows("single-owner", in: text), "The inherited harness pipeline must be visible:\n\(text)")
        #expect(!RenderedUI.shows("relay", in: text), "Floors alone must not show a tier defaulting to relay:\n\(text)")
    }

    @MainActor
    @Test(arguments: [("single-owner", LeafPipeline.relay), ("not-a-pipeline", .singleOwner)])
    func anInvalidOrForbiddenTierEntryBlocksReadinessAndShowsItsRelayFallback(
        entry: (String, LeafPipeline)
    ) throws {
        let (requested, harness) = entry
        let assessment = Self.assess(harness: harness, mapping: #"{"low":"\#(requested)","high":"single-owner"}"#)
        try #require(assessment.config != nil, "A bad pipeline entry is a policy finding, not a decoding failure.")
        let blocker = Self.tierBlockers(in: assessment).contains {
            let message = Self.message(for: $0)
            return Self.words(in: message).contains("low") && message.contains(requested)
        }
        #expect(blocker, "The blocker must identify the low tier and its rejected value \(requested).")
        #expect(assessment.policy.policy.pipeline(for: .low) == .relay)
        if harness == .singleOwner {
            #expect(assessment.policy.policy.pipeline(for: .high) == .singleOwner,
                    "An unknown entry must not discard a valid mapping for another tier.")
        }

        let row = try Self.tierRow(.low, in: assessment.policy)
        let text = try Self.render(row, in: assessment.policy)
        #expect(RenderedUI.shows("relay", in: text), "The Policy pane must show the relay fallback:\n\(text)")
        #expect(RenderedUI.shows(requested, in: text), "The Policy pane must identify \(requested):\n\(text)")
        #expect(["refused", "invalid", "unknown", "blocker", "not allowed", "requires relay"].contains {
            RenderedUI.shows($0, in: text)
        }, "The Policy pane must explain that the request was not applied:\n\(text)")
    }

    @Test(arguments: [false, true])
    func repoWideRelayCapsEveryTierWithoutHidingInvalidValues(withTierMapping: Bool) async throws {
        let allSingleOwner = #"{"low":"single-owner","medium":"single-owner","high":"single-owner"}"#
        let assessment = Self.assess(harness: .singleOwner, global: .relay,
                                     mapping: withTierMapping ? allSingleOwner : nil)
        try #require(assessment.config != nil)
        let policy = assessment.policy.policy
        #expect(policy.pipeline(for: nil) == .relay, "An untiered leaf must use agents.pipeline, not the harness setting.")
        for tier in [LeafTier.low, .medium, .high] {
            #expect(policy.pipeline(for: tier) == .relay)
        }

        let fixture = try Fixture(policy: policy)
        defer { fixture.cleanUp() }
        let parent = try await fixture.addRequirement()
        let node = try await fixture.addLeaf(parent: parent, tier: nil, build: true)
        try await fixture.advanceUntilIdle()
        let flow = await fixture.flow(for: node)
        #expect(flow.writers == Self.writers(for: .relay), "The untiered leaf must run relay writers.")
        #expect(flow.status == "Done")

        guard withTierMapping else { return }
        let invalid = Self.assess(harness: .singleOwner, global: .relay, mapping: #"{"high":"not-a-pipeline"}"#)
        #expect(Self.tierBlockers(in: invalid).contains {
            Self.message(for: $0).contains("not-a-pipeline")
        }, "Selecting repo-wide relay must not hide an unknown value in tiers.pipeline.")
    }

    @MainActor
    @Test
    func policyPaneShowsEachTiersEffectivePipelineAndSource() throws {
        let assessment = Self.assess(harness: .singleOwner, mapping: #"{"low":"single-owner","medium":"relay"}"#)
        // Check the rendering fixture on the existing repo-wide pipeline row before checking the new rows.
        let global = try #require(assessment.policy.settings.first { $0.name == "Pipeline" })
        try Self.expectVisible(global, pipeline: .singleOwner, source: .harness, in: assessment.policy)

        let tierRows: [(LeafTier, LeafPipeline, EffectiveSetting.Source?)] = [
            (.low, .singleOwner, .repo),
            (.medium, .relay, .repo),
            (.high, .relay, nil),
        ]
        for (tier, pipeline, source) in tierRows {
            let row = try Self.tierRow(tier, in: assessment.policy)
            try Self.expectVisible(row, pipeline: pipeline, source: source, in: assessment.policy)
        }
    }

    @Test
    func everyLeafRunRecordsItsPipelineAndTierWithoutChangingUntieredFingerprints() async throws {
        let policy = Self.assess(harness: .singleOwner,
                                 mapping: #"{"low":"single-owner","high":"relay"}"#).policy.policy
        let fixture = try Fixture(policy: policy)
        defer { fixture.cleanUp() }
        let nodes = try await Self.seed([(.low, .singleOwner), (.high, .relay), (nil, .singleOwner)], in: fixture)
        try await fixture.advanceUntilIdle()
        let state = await fixture.ledger.workingState()

        for (node, tier, expected) in nodes {
            let flow = await fixture.flow(for: node)
            try #require(flow.status == "Done", "Only a completed leaf exercises the full set of leaf runs: \(node)")
            try #require(flow.passedReviews.isSuperset(of: [.acceptanceTests, .change]))
            #expect(flow.reviewsWithoutRunID == 0, "Every completed review on \(node) needs a run ID.")
            let roles = Set(flow.runs.values)
            #expect(roles.isSuperset(of: Set(Self.writers(for: expected) + [.verifier, .reviewer])))

            for (run, role) in flow.runs {
                guard let configuration = state.runConfigurations[run] else {
                    Issue.record("Missing \(role.rawValue) run configuration on \(node)")
                    continue
                }
                let parts = configuration.parts
                #expect(parts.role == role)
                #expect(parts.pipelineVariant == expected.rawValue, "\(node) \(role.rawValue) \(run)")
                #expect(parts.tier == tier, "\(node) \(role.rawValue) \(run)")
                let json = Hashing.canonicalJSON(parts)
                let fields = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
                let previousFingerprint = Hashing.sha256(Hashing.canonicalJSON(LegacyParts(parts)))
                if let tier {
                    #expect(fields["tier"] as? String == tier.rawValue)
                    #expect(configuration.fingerprint == Hashing.sha256(json))
                    #expect(configuration.fingerprint != previousFingerprint)
                } else {
                    #expect(fields["tier"] == nil, "The key must be absent, not null.")
                    #expect(configuration.fingerprint == previousFingerprint)
                }
            }
        }
    }

    @Test(arguments: [LeafPipeline.relay, .singleOwner])
    func noTiersSectionPreservesWritersReviewsAndStatuses(harness: LeafPipeline) async throws {
        let fixture = try Fixture(policy: Self.assess(harness: harness).policy.policy)
        defer { fixture.cleanUp() }
        let leaves = try await Self.seed([(nil, harness), (.low, harness)], in: fixture, build: false)
        try await fixture.advanceUntilIdle()
        for (node, _, _) in leaves {
            let beforeBuild = await fixture.flow(for: node)
            #expect(beforeBuild.status == (harness == .relay ? "Ready" : "Specifying"))
            #expect(beforeBuild.writers == (harness == .relay ? [.testAuthor] : []))
            #expect(beforeBuild.passedReviews == (harness == .relay ? [.acceptanceTests] : []))
            try await fixture.openBuild(for: node)
        }
        try await fixture.advanceUntilIdle()
        for (node, _, _) in leaves {
            let afterBuild = await fixture.flow(for: node)
            #expect(afterBuild.writers == Self.writers(for: harness))
            #expect(afterBuild.passedReviews.isSuperset(of: [.acceptanceTests, .change]))
            #expect(afterBuild.ownSuitePassed && afterBuild.landed)
            #expect(afterBuild.status == "Done")
        }
    }

    private static func seed(
        _ leaves: [(LeafTier?, LeafPipeline)], in fixture: Fixture, build: Bool = true
    ) async throws -> [(NodeID, LeafTier?, LeafPipeline)] {
        let requirement = try await fixture.addRequirement()
        var result: [(NodeID, LeafTier?, LeafPipeline)] = []
        for (tier, pipeline) in leaves {
            let node = try await fixture.addLeaf(parent: requirement, tier: tier, build: build)
            result.append((node, tier, pipeline))
        }
        return result
    }

    private static func writers(for pipeline: LeafPipeline) -> [AgentRole] {
        pipeline == .singleOwner ? [.owner] : [.testAuthor, .implementer]
    }

    private static let sampleFloors = #"{"Docs/**":"medium"}"#

    private static func assess(
        harness: LeafPipeline, global: LeafPipeline? = nil, mapping: String? = nil, floors: String? = nil
    ) -> ReadinessRules.Assessment {
        var settings = HarnessSettings()
        settings.pipeline = harness
        settings.review.level = .agent
        let agents = global.map { #","agents":{"pipeline":"\#($0.rawValue)"}"# } ?? ""
        let entries = [mapping.map { #""pipeline":\#($0)"# }, floors.map { #""floors":\#($0)"# }].compactMap { $0 }
        let tiers = entries.isEmpty ? "" : #","tiers":{\#(entries.joined(separator: ","))}"#
        let config = #"{"test":{"command":"swift test"},"leafTests":{"target":"Checks","folder":"Tests/Checks"}\#(agents)\#(tiers)}"#
        let contents = [
            RepoConfig.path: config,
            "Package.swift": #"let package = Package(targets: [.testTarget(name: "Checks")])"#,
            "AGENTS.md": "# Working on the example repo",
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "base", files: contents.keys.sorted(), contents: contents)
        return ReadinessRules.assess(snapshot, harness: settings, baseline: nil)
    }

    private static func message(for finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ").lowercased()
    }

    private static func words(in text: String) -> Set<Substring> {
        Set(text.lowercased().split { !$0.isLetter })
    }

    private static func tierBlockers(in assessment: ReadinessRules.Assessment) -> [Finding] {
        assessment.findings.filter {
            let words = Self.words(in: Self.message(for: $0))
            return $0.severity == .blocker && words.contains("pipeline")
                && !words.isDisjoint(with: ["tiers", "low", "medium", "high"])
        }
    }

    private static func tierRow(_ tier: LeafTier, in policy: EffectivePolicy) throws -> EffectiveSetting {
        try #require(policy.settings.first {
            let words = Self.words(in: $0.name)
            return words.contains("pipeline") && words.contains(Substring(tier.rawValue))
        }, "The Policy pane must provide a pipeline row for \(tier.rawValue).")
    }

    @MainActor
    private static func render(_ row: EffectiveSetting, in policy: EffectivePolicy) throws -> String {
        // Isolate this row so a different setting's value or source cannot satisfy the assertion.
        var isolated = policy
        isolated.settings = [row]
        let model = HarnessViewModel()
        model.policy = isolated
        return try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))
    }

    @MainActor
    private static func expectVisible(
        _ row: EffectiveSetting, pipeline: LeafPipeline, source: EffectiveSetting.Source?, in policy: EffectivePolicy
    ) throws {
        #expect(row.value == pipeline.rawValue)
        if let source { #expect(row.source == source) }
        let text = try Self.render(row, in: policy)
        #expect(RenderedUI.shows(row.name, in: text), "Missing \(row.name):\n\(text)")
        #expect(RenderedUI.shows(pipeline.rawValue, in: text), "Missing \(pipeline.rawValue):\n\(text)")
        // The pane header mentions both "repo" and "harness"; only accept the badge on its own or by the row name.
        let badge = row.source.rawValue
        let standalone = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == badge
        }
        #expect(standalone || RenderedUI.shows("\(row.name) \(badge)", in: text),
                "Missing \(badge) source for \(row.name):\n\(text)")
    }

    private struct LegacyParts: Encodable {
        let harnessBuild: HarnessBuild
        let effectivePolicyJSON: String
        let role: AgentRole
        let model: String
        let effort: String
        let agentRuntimeName: String
        let agentRuntimeVersion: String
        let pipelineVariant: String

        init(_ parts: RunConfigurationParts) {
            harnessBuild = parts.harnessBuild
            effectivePolicyJSON = parts.effectivePolicyJSON
            role = parts.role
            model = parts.model
            effort = parts.effort
            agentRuntimeName = parts.agentRuntimeName
            agentRuntimeVersion = parts.agentRuntimeVersion
            pipelineVariant = parts.pipelineVariant
        }
    }
}
