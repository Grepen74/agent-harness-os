// Expected API: WorkPane's NodeDetail and PolicyPane compare ledger-backed
// requirementWorkflowPinned / workflowSettingTightened events against
// HarnessViewModel.currentWorkflowSettings: RequirementWorkflowSettings?.
// HelpTopic.all and HelpView(topic:) expose the new help page through the existing window.
// Reviewer-only criterion 4: the pinning, tightening, and repin guidance in docs/real-repo-mode.md.

import AgentOSTestSupport
import Foundation
import SwiftUI
import Testing
@testable import AgentOSCore
@testable import AgentOSUI

@Suite(.serialized)
@MainActor
struct GH_260Tests {
    @Test func workDetailsListThePinnedReviewSettingsAndEveryAgentRole() async throws {
        let fixture = try Fixture(current: Self.pinned)
        let id = try await fixture.requirement("GH-PINNED", pin: Self.pinned)
        let details = try Self.details(id, in: fixture.model)

        Self.expectSettings(Self.pinned, in: details)
        #expect(!RenderedUI.shows("differs", in: details.text))
        #expect(!RenderedUI.shows(String(Self.pinned.digest.suffix(16)), in: details.text),
                "Show a short SHA-256, not all 64 digits.")
    }

    @Test func workDetailsMarkEachChangedSettingBesideItsCurrentValue() async throws {
        let fixture = try Fixture(current: Self.changed)
        let id = try await fixture.requirement("GH-OLDER", pin: Self.pinned)
        let details = try Self.details(id, in: fixture.model)

        Self.expectSettings(Self.pinned, comparedTo: Self.changed, in: details)
        details.expectRow(["Search"], ["agent+human"], excluding: ["differs", "current"])
    }

    @Test func workDetailsShowRecordedStricterValuesEvenAfterCurrentSettingsLoosen() async throws {
        var original = Self.pinned
        original.level = .none
        original.areaLevel = .none
        original.guesswork = .autonomous
        let fixture = try Fixture(current: Self.pinned)
        let id = try await fixture.requirement("GH-TIGHTENED", pin: original)
        try await fixture.record(id, [
            .workflowSettingTightened(setting: "review.level", pinnedValue: "none", appliedValue: "agent+human"),
            .workflowSettingTightened(setting: "review.areas.Billing", pinnedValue: "none", appliedValue: "agent+human"),
            .workflowSettingTightened(setting: "agents.guesswork", pinnedValue: "autonomous", appliedValue: "ask"),
        ])

        let details = try Self.details(id, in: fixture.model)
        details.expectRow(["review.level", "review level"], ["agent+human", "current", "agent", "differs"])
        details.expectRow(["Billing"], ["agent+human", "current", "agent", "differs"])
        details.expectRow(["guesswork"], ["ask", "current", "assume-and-report", "differs"])
        details.expectRow(["review.maxRounds", "max rounds"], ["7"], excluding: ["differs", "current"])
    }

    @Test func policyCountsOnlyStartedUnfinishedRequirementsWithDifferentWorkflowSettings() async throws {
        let fixture = try Fixture(current: Self.pinned)
        var olderRounds = Self.pinned
        olderRounds.maxRounds = 3
        var olderInstructions = Self.pinned
        olderInstructions.instructions = "Earlier instructions at the same path."

        let blocked = try await fixture.requirement("GH-BLOCKED", pin: olderRounds)
        try await fixture.record(blocked, [.flagSet(.blocked, reason: "Waiting for a dependency")])
        let olderFile = try await fixture.requirement("GH-OLDER-FILE", pin: olderInstructions)
        _ = try await fixture.requirement("GH-CURRENT", pin: Self.pinned)
        _ = try await fixture.requirement("GH-NOT-STARTED", pin: nil)
        _ = try await fixture.requirement("GH-DONE", pin: olderRounds, ending: [.requirementMerged(commit: "abcd1234")])
        _ = try await fixture.requirement("GH-CLOSED", pin: olderRounds, ending: [.ticketClosed])

        // A safety setting change must not make the matching requirement count as older.
        fixture.model.policy?.policy.maxAttempts = 1
        let text = try Self.policyText(fixture.model)
        let notice = "running requirements use older workflow settings."
        let advice = "Add harness:repin to a requirement to move it to the current ones."
        #expect(RenderedUI.shows("2 \(notice)", in: text), "Policy pane:\n\(text)")
        #expect(RenderedUI.shows(advice, in: text), "Policy pane:\n\(text)")

        try await fixture.record(blocked, [Self.pinEvent(Self.pinned)], by: .human("Morgan"))
        try await fixture.record(olderFile, [.ticketClosed])
        let noOlder = try Self.policyText(fixture.model)
        #expect(!RenderedUI.shows(notice, in: noOlder), "Policy pane:\n\(noOlder)")
        #expect(!RenderedUI.shows(advice, in: noOlder), "Policy pane:\n\(noOlder)")
    }

    @Test func helpListsBothTopicsAndExplainsPinningTighteningAndRepin() throws {
        let topic = try #require(HelpTopic.all.first {
            let title = $0.title.lowercased()
            return title.contains("pin") && (title.contains("workflow") || title.contains("settings"))
        }, "The Help window must offer a topic on pinned workflow settings.")
        let text = try RenderedUI.text(of: HelpView(topic: topic), size: CGSize(width: 1_080, height: 1_150))

        #expect(RenderedUI.shows(topic.title, in: text))
        #expect(RenderedUI.shows("Running benchmarks", in: text))
        for setting in ["review", "instructions", "guesswork", "pipeline", "model", "effort"] {
            #expect(RenderedUI.shows(setting, in: text), "The help page should explain that \(setting) is pinned:\n\(text)")
        }
        #expect(RenderedUI.shows("first gate", in: text)
                || (RenderedUI.shows("breakdown", in: text) && RenderedUI.shows("build", in: text)),
                "Explain when the harness pins a requirement:\n\(text)")
        #expect(RenderedUI.shows("stricter", in: text) && RenderedUI.shows("agent+human", in: text),
                "Explain how stricter settings apply:\n\(text)")
        #expect(RenderedUI.shows("harness:repin", in: text) && RenderedUI.shows("current", in: text),
                "Show how to move a requirement to current settings:\n\(text)")
        #expect(["step is running", "step running", "steps are running", "work is running",
                 "idle", "between steps", "step finishes", "no step"].contains {
            RenderedUI.shows($0, in: text)
        }, "Say when a requirement can repin:\n\(text)")
    }

    @Test func rendererReadsExistingWorkPolicyAndHelpContent() async throws {
        let fixture = try Fixture(current: Self.pinned)
        let id = try await fixture.requirement("GH-PROBE", pin: nil)
        let details = try Self.details(id, in: fixture.model)
        details.expectRow(["Phase"], ["specified"])
        details.expectRow(["Ticket"], ["GH-PROBE"])
        #expect(RenderedUI.shows("Max attempts", in: try Self.policyText(fixture.model)))
        let help = try RenderedUI.text(of: HelpView(), size: CGSize(width: 1_080, height: 1_150))
        #expect(RenderedUI.shows("Running benchmarks", in: help))
        #expect(RenderedUI.shows("What you need", in: help))
    }

    private static func details(_ id: NodeID, in model: HarnessViewModel) throws -> DetailText {
        let node = try #require(model.state.nodes[id])
        let image = try RenderedUI.image(of: NodeDetail(node: node).environment(model),
                                         size: CGSize(width: 1_180, height: 900))
        return DetailText(lines: try RenderedUI.lines(in: image))
    }

    private static func policyText(_ model: HarnessViewModel) throws -> String {
        try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1_160, height: 1_100))
    }

    private static func expectSettings(_ pin: Settings, comparedTo current: Settings? = nil, in detail: DetailText) {
        var missing: [String] = []
        func row(_ labels: [String], _ saved: [String], _ now: [String]) {
            let values = saved + (current == nil ? [] : ["differs", "current"] + now)
            if !detail.hasRow(labels, values) {
                missing.append("\(labels[0]): \(values.joined(separator: ", "))")
            }
        }
        row(["review.level", "review level"], [pin.level.rawValue], [current?.level.rawValue].compactMap { $0 })
        row(["Billing"], [pin.areaLevel.rawValue], [current?.areaLevel.rawValue].compactMap { $0 })
        row(["review.maxRounds", "max rounds"], ["\(pin.maxRounds)"], current.map { ["\($0.maxRounds)"] } ?? [])
        row(["reviewer model", "review.reviewer", "review model"], [pin.reviewer], current.map { [$0.reviewer] } ?? [])
        row(["guesswork"], [pin.guesswork.rawValue], [current?.guesswork.rawValue].compactMap { $0 })
        row(["pipeline"], [pin.pipeline.rawValue], [current?.pipeline.rawValue].compactMap { $0 })
        row([pin.path], [String(pin.digest.prefix(8))],
            current.map { [$0.path, String($0.digest.prefix(8))] } ?? [])
        for (role, run) in pin.runs {
            let labels = [role.rawValue, role.title, role.job]
            let now = current?.runs[role]
            row(labels, [run.model], now.map { [$0.model] } ?? [])
            row(labels, [run.effort], now.map { [$0.effort] } ?? [])
        }
        #expect(missing.isEmpty, "Missing workflow setting rows:\n\(missing.sorted().joined(separator: "\n"))\nDetails:\n\(detail.text)")
    }

    @MainActor
    private struct DetailText {
        let lines: [RenderedUI.Line]
        var text: String { lines.map(\.text).joined(separator: "\n") }

        func expectRow(_ labels: [String], _ values: [String], excluding excluded: [String] = [],
                       sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(hasRow(labels, values, excluding: excluded),
                    "Expected \(labels.joined(separator: " or ")) with \(values) on the same row, without \(excluded). Details:\n\(text)",
                    sourceLocation: sourceLocation)
        }

        func hasRow(_ labels: [String], _ values: [String], excluding excluded: [String] = []) -> Bool {
            let matching = lines.filter { line in labels.contains { RenderedUI.shows($0, in: line.text) } }
            let rows = matching.map { anchor in
                lines.filter { line in
                    abs(line.box.midY - anchor.box.midY) <= max(line.box.height, anchor.box.height) / 2
                }.map(\.text).joined(separator: " ")
            }
            return rows.contains { row in
                values.allSatisfy { Self.showsValue($0, in: row) }
                    && excluded.allSatisfy { !RenderedUI.shows($0, in: row) }
            }
        }

        private static func showsValue(_ value: String, in row: String) -> Bool {
            switch value {
            case "agent":
                row.range(of: #"\bagent\b(?!\s*\+)"#, options: [.regularExpression, .caseInsensitive]) != nil
            case "high", "low", "3", "4", "7":
                row.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .contains { RenderedUI.shows(value, in: String($0)) && $0.count == value.count }
            default:
                RenderedUI.shows(value, in: row)
            }
        }
    }

    private static let pinned = Settings(
        level: .agent, areaLevel: .agent, maxRounds: 7, reviewer: "audit-orchid",
        guesswork: .assumeAndReport, pipeline: .relay, path: "guides/review.md",
        instructions: "Original instructions for review.",
        runs: [
            .decomposer: AgentRunSettings(model: "silver-orchid", effort: "minimal"),
            .testAuthor: AgentRunSettings(model: "gold-orchid", effort: "low"),
            .implementer: AgentRunSettings(model: "copper-orchid", effort: "medium"),
            .owner: AgentRunSettings(model: "jade-orchid", effort: "high"),
            .diagnoser: AgentRunSettings(model: "ruby-orchid", effort: "xhigh"),
            .reviewer: AgentRunSettings(model: "audit-orchid", effort: "max"),
        ]
    )

    private static let changed = Settings(
        level: .agentAndHuman, areaLevel: .agentAndHuman, maxRounds: 4, reviewer: "audit-maple",
        guesswork: .autonomous, pipeline: .singleOwner, path: "rules/review.md",
        instructions: "Replacement instructions for review.",
        runs: [
            .decomposer: AgentRunSettings(model: "silver-maple", effort: "medium"),
            .testAuthor: AgentRunSettings(model: "gold-maple", effort: "high"),
            .implementer: AgentRunSettings(model: "copper-maple", effort: "max"),
            .owner: AgentRunSettings(model: "jade-maple", effort: "minimal"),
            .diagnoser: AgentRunSettings(model: "ruby-maple", effort: "low"),
            .reviewer: AgentRunSettings(model: "audit-maple", effort: "medium"),
        ]
    )

    private struct Settings {
        var level: ReviewLevel
        var areaLevel: ReviewLevel
        var maxRounds: Int
        let reviewer: String
        var guesswork: Guesswork
        let pipeline: LeafPipeline
        let path: String
        var instructions: String
        let runs: [AgentRole: AgentRunSettings]

        var digest: String { Hashing.sha256(instructions) }

        var policy: AgentOSCore.Policy {
            var policy = AgentOSCore.Policy(guesswork: guesswork)
            policy.review.level = level
            policy.review.areas = ["Billing": areaLevel, "Search": .agentAndHuman]
            policy.review.maxRounds = maxRounds
            policy.review.reviewer.model = reviewer
            policy.review.instructions = path
            policy.pipeline = pipeline
            return policy
        }

        var workflow: RequirementWorkflowSettings {
            let blobID = String(Hashing.sha256("blob:\(instructions)").prefix(40))
            let file = PinnedReviewInstructions(path: path, blobID: blobID, sha256: digest)
            let agentRuns = Dictionary(uniqueKeysWithValues: runs.map { ($0.key.rawValue, $0.value) })
            return RequirementWorkflowSettings(policy: policy, agentRuns: agentRuns, reviewInstructions: file)
        }
    }

    private static func pinEvent(_ settings: Settings) -> EventKind {
        let workflow = settings.workflow
        let artifact = StoredArtifact(path: "artifacts/\(settings.digest)-review-instructions", sha256: settings.digest)
        return .requirementWorkflowPinned(settings: workflow, fingerprint: Hashing.sha256(Hashing.canonicalJSON(workflow)),
                                          artifact: artifact)
    }

    @MainActor
    private final class Fixture {
        let model = HarnessViewModel()
        let ledger: Ledger

        init(current: Settings) throws {
            ledger = try Ledger()
            var effective = EffectivePolicy.resolve(harness: HarnessSettings(), repo: nil, defaultBranch: "main")
            effective.policy = current.policy
            model.policy = effective
            model.currentWorkflowSettings = current.workflow
        }

        func requirement(_ ticket: String, pin: Settings?, ending: [EventKind] = []) async throws -> NodeID {
            let id = "wn-\(ticket)"
            let spec = NodeSpec(id: id, parent: nil, kind: .composite, title: ticket,
                                intent: "Observe requirement workflow settings", acceptanceCriteria: [])
            try await record(id, [.nodeCreated(spec: spec, ticket: ticket)])
            if let pin {
                try await record(id, [.gateOpened(.breakdown), GH_260Tests.pinEvent(pin)], by: .human("Morgan"))
            }
            if !ending.isEmpty { try await record(id, ending) }
            return id
        }

        func record(_ id: NodeID, _ events: [EventKind], by: Participant = .reconciler) async throws {
            try await ledger.append(events.map { LedgerEvent(node: id, by: by, kind: $0) })
            model.state = await ledger.workingState()
            model.records = await ledger.allRecords()
        }
    }
}
