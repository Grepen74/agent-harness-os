// Expected API: HarnessSettings.pipeline and Policy.pipeline use LeafPipeline (.relay, .singleOwner).
// PipelinePicker(settings: Binding<HarnessSettings>) offers the Settings choices; PolicyPane shows the
// resolved Pipeline setting. RepositorySession records it in RunConfigurationParts.pipelineVariant.
// Diff review: SettingsView embeds the shared picker (the app is outside the package test target).
// Criterion 6 is documentation-only: the policy table, repo config reference and run configuration records.

import AgentOSUI
import AgentOSTestSupport
import Foundation
import SwiftUI
import Testing
@testable import AgentOSAdapters
@testable import AgentOSCore

@Suite struct GH_184Tests {
    @Test
    func newAndLegacyHarnessSettingsDefaultToRelay() throws {
        #expect(HarnessSettings().pipeline == .relay)
        let legacy = try JSONDecoder().decode(HarnessSettings.self, from: Data(#"{"maxAttempts":7}"#.utf8))
        #expect(legacy.pipeline == .relay)
        #expect(legacy.maxAttempts == 7, "Loading old settings must not replace them with a fresh profile.")
    }

    @MainActor
    @Test(arguments: [
        (LeafPipeline.relay, "relay"),
        (.singleOwner, "single-owner"),
    ])
    func theSettingsPickerOffersEachPipelineAndTheSelectionSurvivesSaving(
        choice: (LeafPipeline, String)
    ) throws {
        let (pipeline, label) = choice
        let saved = try JSONEncoder().encode(Self.harness(pipeline))
        let restored = try JSONDecoder().decode(HarnessSettings.self, from: saved)
        #expect(restored.pipeline == pipeline)
        try Self.expectPickerShows(PipelinePicker(settings: .constant(Self.harness(pipeline))), selection: label)
    }

    @Test(arguments: [
        (LeafPipeline.relay, nil as String?, LeafPipeline.relay),
        (.singleOwner, nil, .singleOwner),
        (.singleOwner, "relay", .relay),
        (.relay, "relay", .relay),
        (.singleOwner, "single-owner", .singleOwner),
    ])
    func theRepoCanKeepOrRestrictButCannotReplaceTheAllowedHarnessPipeline(
        choice: (LeafPipeline, String?, LeafPipeline)
    ) throws {
        let (harness, requested, expected) = choice
        let assessment = Self.assess(harness, requested: requested)
        try #require(assessment.config != nil)
        #expect(assessment.policy.policy.pipeline == expected)
        #expect(!assessment.findings.contains { Self.isPipelineBlocker($0) })
        if requested == nil {
            let withoutRepo = EffectivePolicy.resolve(harness: Self.harness(harness), repo: nil, defaultBranch: "main")
            #expect(withoutRepo.policy.pipeline == expected)
        }
    }

    @Test
    func requestingSingleOwnerWhenTheHarnessRequiresRelayProducesAReadinessBlocker() throws {
        let assessment = Self.assess(.relay, requested: "single-owner")

        #expect(assessment.policy.policy.pipeline == LeafPipeline.relay)
        let blocker = try #require(assessment.findings.first(where: Self.isPipelineBlocker))
        let message = Self.message(for: blocker)
        #expect(message.contains("single-owner"))
        #expect(message.contains("relay"))
    }

    @Test(arguments: [LeafPipeline.relay, LeafPipeline.singleOwner])
    func anUnknownRepoPipelineNamesBothKnownValuesAndKeepsTheHarnessChoice(harness: LeafPipeline) throws {
        let assessment = Self.assess(harness, requested: "unrecognized-mode")

        #expect(assessment.config != nil, "An invalid pipeline must not discard the entire repo config.")
        #expect(assessment.policy.policy.pipeline == harness)
        let blocker = try #require(assessment.findings.first(where: Self.isPipelineBlocker))
        let message = Self.message(for: blocker)
        #expect(message.contains("unrecognized-mode"))
        #expect(message.contains("relay"))
        #expect(message.contains("single-owner"))
    }

    @MainActor
    @Test(arguments: [
        (LeafPipeline.singleOwner, nil as String?, "single-owner", EffectiveSetting.Source.harness, nil as String?),
        (.singleOwner, "relay", "relay", .repo, nil),
        (.relay, "relay", "relay", .repo, nil),
        (.singleOwner, "single-owner", "single-owner", .harness, nil),
        (.relay, "single-owner", "relay", .harness, "refused"),
        (.singleOwner, "unrecognized-mode", "single-owner", .harness, "invalid"),
    ])
    func thePolicyPaneShowsWhichPipelineAppliesItsSourceAndWhyARepoValueWasIgnored(
        choice: (LeafPipeline, String?, String, EffectiveSetting.Source, String?)
    ) throws {
        let (harness, requested, effective, source, reason) = choice
        let policy = Self.assess(harness, requested: requested).policy
        let rows = policy.settings.filter { $0.name == "Pipeline" }
        try #require(rows.count == 1, "The Policy pane needs one unambiguous Pipeline row.")
        let row = try #require(rows.first)
        #expect(row.value == effective)
        #expect(row.source == source)
        let text = try Self.policyText(policy, showing: row)
        #expect(RenderedUI.shows("Pipeline", in: text), "Missing pipeline row:\n\(text)")
        #expect(RenderedUI.shows(effective, in: text), "Missing effective pipeline:\n\(text)")
        Self.expectSource(source, for: row.name, in: text)
        if let reason {
            #expect(RenderedUI.shows(reason, in: text), "Missing \(reason) note:\n\(text)")
            let ignored = try #require(requested)
            #expect(RenderedUI.shows(ignored, in: text), "The note should name the ignored value:\n\(text)")
        }
    }

    @Test(arguments: AgentRole.allCases.filter { $0 != .verifier }, [
        (LeafPipeline.relay, nil as String?, "relay"),
        (.singleOwner, nil, "single-owner"),
        (.singleOwner, "relay", "relay"),
    ])
    func eachAgentRoleRecordsTheEffectivePipelineRatherThanTheHarnessDefault(
        role: AgentRole, choice: (LeafPipeline, String?, String)
    ) async throws {
        let (harness, requested, expected) = choice
        let session = try Self.session(harness, requested: requested)
        let configuration = try await Self.recordRun("pipeline-run", role: role, in: session)
        #expect(configuration.parts.pipelineVariant == expected)
    }

    @Test
    func changingOnlyTheEffectivePipelineChangesTheRunFingerprint() async throws {
        let relay = try Self.session(.relay)
        let singleOwner = try Self.session(.singleOwner)
        let first = try await Self.recordRun("relay-first", role: .decomposer, in: relay)
        let repeatRun = try await Self.recordRun("relay-repeat", role: .decomposer, in: relay)
        let changed = try await Self.recordRun("owner-pipeline", role: .decomposer, in: singleOwner)

        #expect(first.parts.pipelineVariant == "relay")
        #expect(changed.parts.pipelineVariant == "single-owner")
        #expect(first.fingerprint == repeatRun.fingerprint, "Run identity is not a configuration change.")
        #expect(first.fingerprint != changed.fingerprint)
    }

    private static func harness(_ pipeline: LeafPipeline) -> HarnessSettings {
        var settings = HarnessSettings()
        settings.pipeline = pipeline
        return settings
    }

    private static func configJSON(requested: String?) -> String {
        let agents = requested.map { #","agents":{"pipeline":"\#($0)"}"# } ?? ""
        return #"{"test":{"command":"swift test"},"leafTests":{"target":"Checks","folder":"Tests/Checks"}\#(agents)}"#
    }

    private static func assess(_ pipeline: LeafPipeline, requested: String?) -> ReadinessRules.Assessment {
        let contents = [
            "Package.swift": "let package = Package(targets: [.testTarget(name: \"Checks\")])",
            RepoConfig.path: Self.configJSON(requested: requested),
        ]
        let snapshot = RepositorySnapshot(
            branch: "main", commit: "base-184", files: contents.keys.sorted(), contents: contents)
        return ReadinessRules.assess(snapshot, harness: Self.harness(pipeline), baseline: nil)
    }

    private static func isPipelineBlocker(_ finding: Finding) -> Bool {
        finding.severity == .blocker && Self.message(for: finding).contains("pipeline")
    }

    private static func message(for finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ").lowercased()
    }

    @MainActor
    private static func expectPickerShows<Control: View>(_ picker: Control, selection: String) throws {
        let text = try RenderedUI.text(of: picker.fixedSize(), size: CGSize(width: 520, height: 100))
        #expect(RenderedUI.shows("Pipeline", in: text), "Missing Settings picker:\n\(text)")
        #expect(RenderedUI.shows(selection, in: text), "Missing choice \(selection):\n\(text)")
    }

    @MainActor
    private static func policyText(_ policy: EffectivePolicy, showing row: EffectiveSetting) throws -> String {
        var isolated = policy
        isolated.settings = [row]
        let model = HarnessViewModel()
        model.policy = isolated
        return try RenderedUI.text(
            of: PolicyPane().environment(model), size: CGSize(width: 850, height: 420))
    }

    @MainActor
    private static func expectSource(_ source: EffectiveSetting.Source, for label: String, in text: String) {
        let standalone = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == source.rawValue
        }
        #expect(standalone || RenderedUI.shows(label + " " + source.rawValue, in: text),
                "Missing \(source.rawValue) source for \(label):\n\(text)")
    }

    private static func session(_ pipeline: LeafPipeline, requested: String? = nil) throws -> RepositorySession {
        let assessment = Self.assess(pipeline, requested: requested)
        let config = try #require(assessment.config)
        let root = FileManager.default.temporaryDirectory.appending(path: "GH184-\(UUID())")
        var team = AgentTeam(name: "GH184", decomposer: UnusedAgent(), testAuthor: UnusedAgent(), implementer: UnusedAgent())
        team.runSettings = { _ in AgentRunSettings(model: "fixed-model", effort: "high") }
        // The claim path uses an in-memory ledger and never creates the workspace or runs a command.
        return try RepositorySession(
            location: RepositoryLocation(root: root, identity: "GH184", branch: "main", commit: "base-184"),
            storage: root.appending(path: "storage"), ledger: Ledger(), config: config, policy: assessment.policy,
            team: team, harnessBuild: HarnessBuild(commit: nil, modified: false))
    }

    private static func recordRun(
        _ run: RunID, role: AgentRole, in session: RepositorySession
    ) async throws -> RecordedRunConfiguration {
        let claim = try await session.reconciler.agentRunStarted(run, role)
        try await session.ledger.append(claim.map { LedgerEvent(node: nil, by: .reconciler, kind: $0) })
        let state = await session.ledger.workingState()
        return try #require(state.runConfigurations[run], "Missing configuration for \(role.rawValue) run \(run).")
    }

    private struct UnusedAgent: Decomposer, TestAuthor, Implementer {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { Breakdown(children: []) }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport { AgentReport() }
        func implement(_ task: AgentTask) async throws -> AgentReport { AgentReport() }
    }
}
