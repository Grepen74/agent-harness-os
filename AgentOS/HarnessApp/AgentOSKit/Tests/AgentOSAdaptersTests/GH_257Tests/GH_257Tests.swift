// API: A replacement Reconciler reads the same Ledger and uses its own Policy and AgentTeam as
// current settings. Each root's tightening is recorded as EventKind.workflowSettingTightened
// (setting: String, pinnedValue: String?, appliedValue: String). Workspace.reviewInstructions(at:)
// supplies committed instruction bytes and their blob ID for pinning.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_257Tests {
    @Test(arguments: [ReviewLevel.none, .agent])
    func stricterOverallReviewAppliesToTheNextLandingRound(pinned: ReviewLevel) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.requirement()
        let leaf = try await fixture.leaf(under: root)
        try await fixture.round(fixture.reconciler(Self.policy(review: pinned)))

        try await fixture.queue(leaf)
        let applied: ReviewLevel = pinned == .none ? .agent : .agentAndHuman
        let current = try fixture.reconciler(Self.policy(review: applied), reopeningLedger: true)
        try await fixture.round(current)

        let reviewed = try await fixture.node(leaf)
        #expect(reviewed.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(reviewed.awaitingHumanReview == (applied == .agentAndHuman))
        #expect((reviewed.landedCommit != nil) == (applied == .agent))
        #expect(await fixture.tightenings().contains(Tightening(root, "review.level", pinned.rawValue, applied.rawValue)))
    }

    @Test(arguments: [false, true])
    func aStricterOrNewAreaRuleAppliesOnlyToMatchingNodes(wasPinned: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.requirement()
        let billing = try await fixture.leaf(under: root, area: "Services/Billing/Invoices")
        let search = try await fixture.leaf(under: root, area: "Services/Search")
        let area = "Services/Billing"
        let pinned = Self.policy(review: .agent, areas: wasPinned ? [area: .agent] : [:])
        try await fixture.round(fixture.reconciler(pinned))

        let current = try fixture.reconciler(Self.policy(review: .agent, areas: [area: .agentAndHuman]))
        try await fixture.queue(billing)
        try await fixture.round(current)
        let matching = try await fixture.node(billing)
        #expect(matching.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(matching.awaitingHumanReview)
        #expect(matching.landedCommit == nil)
        #expect(await fixture.tightenings().contains(
            Tightening(root, "review.areas.\(area)", wasPinned ? "agent" : nil, "agent+human")))

        try await fixture.queue(search)
        try await fixture.round(current)
        let unrelated = try await fixture.node(search)
        #expect(unrelated.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(unrelated.landedCommit != nil)
    }

    @Test(arguments: [Guesswork.autonomous, .assumeAndReport])
    func stricterGuessworkStopsTheNextLeafRunForInput(pinned: Guesswork) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.requirement()
        let leaf = try await fixture.leaf(under: root)
        try await fixture.round(fixture.reconciler(Self.policy(guesswork: pinned)))

        let question = "Which rounding rule applies?"
        let assumption = "Use round-to-even."
        let applied: Guesswork = pinned == .autonomous ? .assumeAndReport : .ask
        let report = pinned == .autonomous
            ? AgentReport(questions: [AgentQuestion(question: question, suggestion: assumption)])
            : AgentReport(assumptions: [assumption])
        let agent = ImplementerProbe(report: report)
        let current = try fixture.reconciler(Self.policy(guesswork: applied), implementer: agent)
        try await fixture.openBuild(of: leaf)
        try await fixture.round(current)

        #expect(await agent.tasks.map(\.guesswork) == [applied])
        let waiting = try await fixture.node(leaf)
        #expect(waiting.openQuestions.map(\.question) == [pinned == .autonomous ? question : assumption])
        #expect(await fixture.tracker.ticket(waiting.ticket)?.status == "Needs input")
        #expect(await fixture.tightenings().contains(Tightening(root, "agents.guesswork", pinned.rawValue, applied.rawValue)))
    }

    @Test func eachRunningRequirementRecordsEachTighteningOnceAcrossRoundsAndReloads() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try await fixture.requirement()
        let second = try await fixture.requirement()
        _ = try await fixture.requirement(started: false)
        _ = try await fixture.leaf(under: first)
        _ = try await fixture.leaf(under: second)
        let pinned = Self.policy(areas: ["Billing": ReviewLevel.none])
        try await fixture.round(fixture.reconciler(pinned))
        #expect(await fixture.tightenings().isEmpty)

        var current = Self.policy(review: .agent, areas: ["Billing": .agent, "Search": .agentAndHuman],
                                  guesswork: .assumeAndReport)
        let expected = [first, second].flatMap { root in [
            Tightening(root, "review.level", "none", "agent"),
            Tightening(root, "review.areas.Billing", "none", "agent"),
            Tightening(root, "review.areas.Search", nil, "agent+human"),
            Tightening(root, "agents.guesswork", "autonomous", "assume-and-report"),
        ] }
        let runner = try fixture.reconciler(current)
        try await fixture.round(runner)
        await fixture.expectTightenings(expected)
        try await fixture.round(runner)
        try await fixture.round(fixture.reconciler(current, reopeningLedger: true))
        await fixture.expectTightenings(expected)

        current.review.level = .agentAndHuman
        current.guesswork = .ask
        try await fixture.round(fixture.reconciler(current))
        await fixture.expectTightenings(expected + [first, second].flatMap { root in [
            Tightening(root, "review.level", "none", "agent+human"),
            Tightening(root, "agents.guesswork", "autonomous", "ask"),
        ] })
    }

    @Test func looserSettingsLeavePinsInPlaceButApplyToNewRequirements() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let running = try await fixture.requirement()
        let billing = try await fixture.leaf(under: running, area: "Billing")
        let search = try await fixture.leaf(under: running, area: "Search")
        let runningBuild = try await fixture.leaf(under: running, area: "Accounts")
        let pinned = Self.policy(review: .agent, areas: ["Billing": .agentAndHuman], guesswork: .assumeAndReport)
        try await fixture.round(fixture.reconciler(pinned))

        let question = AgentQuestion(question: "Which rounding rule applies?", suggestion: "Use round-to-even.")
        let agent = ImplementerProbe(report: AgentReport(questions: [question]))
        let loose = try fixture.reconciler(Self.policy(areas: ["Billing": ReviewLevel.none]), implementer: agent)
        try await fixture.queue(billing)
        try await fixture.round(loose)
        #expect(try await fixture.node(billing).awaitingHumanReview)

        try await fixture.queue(search)
        try await fixture.round(loose)
        let agentOnly = try await fixture.node(search)
        #expect(agentOnly.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(agentOnly.landedCommit != nil)

        let fresh = try await fixture.requirement()
        let freshBilling = try await fixture.leaf(under: fresh, area: "Billing")
        let freshBuild = try await fixture.leaf(under: fresh, area: "Orders")
        try await fixture.queue(freshBilling)
        try await fixture.round(loose)
        let unreviewed = try await fixture.node(freshBilling)
        #expect(unreviewed.reviews.isEmpty)
        #expect(unreviewed.landedCommit != nil)

        try await fixture.openBuild(of: runningBuild)
        try await fixture.openBuild(of: freshBuild)
        try await fixture.round(loose)
        #expect(try await fixture.node(runningBuild).openQuestions.contains(question))
        #expect(try await fixture.node(freshBuild).lastSubmission != nil)
        let guesswork = await agent.tasks
        #expect(guesswork.first { $0.spec.id == runningBuild }?.guesswork == .assumeAndReport)
        #expect(guesswork.first { $0.spec.id == freshBuild }?.guesswork == .autonomous)
        #expect(await fixture.tightenings().isEmpty)
    }

    @Test func appliedTighteningsSurviveWeakerSettingsAndLedgerReplay() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.requirement()
        let billing = try await fixture.leaf(under: root, area: "Billing")
        let search = try await fixture.leaf(under: root, area: "Search")
        let shipping = try await fixture.leaf(under: root, area: "Shipping")
        let build = try await fixture.leaf(under: root, area: "Accounts")
        try await fixture.round(fixture.reconciler(Self.policy(areas: ["Billing": ReviewLevel.none])))
        let strict = Self.policy(review: .agent, areas: ["Billing": .agentAndHuman, "Search": .agentAndHuman],
                                 guesswork: .ask)
        try await fixture.round(fixture.reconciler(strict))
        let recorded = await fixture.tightenings()
        #expect(recorded.count == 4)

        // Guesswork is still stricter than the pin, but weaker than the applied value.
        // Removing Search's rule must not undo it either.
        let weaker = Self.policy(areas: ["Billing": ReviewLevel.none], guesswork: .assumeAndReport)
        let assumption = "Use round-to-even."
        let agent = ImplementerProbe(report: AgentReport(assumptions: [assumption]))
        let resumed = try fixture.reconciler(weaker, implementer: agent, reopeningLedger: true)
        for leaf in [billing, search, shipping] {
            try await fixture.queue(leaf)
            try await fixture.round(resumed)
            let reviewed = try await fixture.node(leaf)
            #expect(reviewed.reviews.contains { $0.stage == .change && $0.result.passed })
            #expect(reviewed.awaitingHumanReview == (leaf != shipping))
        }
        try await fixture.openBuild(of: build)
        try await fixture.round(resumed)
        #expect(await agent.tasks.map(\.guesswork) == [.ask])
        #expect(try await fixture.node(build).openQuestions.map(\.question) == [assumption])
        await fixture.expectTightenings(recorded)
    }

    @Test func unorderedChangesNeitherAlterRunningWorkNorRecordATightening() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.requirement()
        let leaf = try await fixture.leaf(under: root)

        let instructions = "Require evidence for every acceptance criterion."
        let originalPath = "review-original.md"
        let currentPath = "review-new.md"
        let currentInstructions = "Use the new review rubric."
        var pinned = Self.policy(review: .agent)
        pinned.review.instructions = originalPath
        pinned.review.reviewer.model = "review-original"
        pinned.review.maxRounds = 1
        try await fixture.setInstructions([originalPath: instructions])
        try await fixture.round(fixture.reconciler(pinned, modelSuffix: "original"))

        var current = pinned
        current.review.maxRounds = 4
        current.review.instructions = currentPath
        current.review.reviewer.model = "review-new"
        current.pipeline = .singleOwner
        try await fixture.setInstructions([
            originalPath: "Edited content at the old path.",
            currentPath: currentInstructions,
        ])

        let reviewer = ReviewProbe(passes: false)
        let resumed = try fixture.reconciler(current, reviewer: reviewer,
                                             modelSuffix: "new", reopeningLedger: true)
        try await fixture.openBuild(of: leaf)
        let escalated = try await fixture.runUntilChangeReviewed(leaf, with: resumed)
        let implementerRun = await fixture.run(for: .implementer, on: leaf)
        #expect(implementerRun != nil, "The existing relay leaf should use its implementer, not an owner")
        #expect(await fixture.run(for: .owner, on: leaf) == nil)
        if let implementerRun {
            let settings = await fixture.settings(for: implementerRun, on: leaf)
            #expect(settings == AgentRunSettings(model: "implementer-original", effort: "low"))
        }

        let review = try #require(escalated.reviews.first { $0.stage == .change })
        #expect(!review.result.passed)
        let reviewRun = try #require(review.run)
        #expect(await fixture.settings(for: reviewRun, on: leaf)?.model == "review-original")
        #expect(await reviewer.requests.first { $0.spec.id == leaf }?.instructions == instructions)
        #expect(escalated.flags[.escalated] != nil,
                "One failed review should exhaust the pinned budget")

        let fresh = try await fixture.requirement()
        let freshLeaf = try await fixture.leaf(under: fresh, area: "Orders")
        try await fixture.openBuild(of: freshLeaf)
        let freshNode = try await fixture.runUntilChangeReviewed(freshLeaf, with: resumed)
        let ownerRun = try #require(await fixture.run(for: .owner, on: freshLeaf))
        #expect(await fixture.settings(for: ownerRun, on: freshLeaf) == AgentRunSettings(model: "owner-new", effort: "high"))
        let freshReview = try #require(freshNode.reviews.first { $0.stage == .change })
        let freshReviewRun = try #require(freshReview.run)
        #expect(await fixture.settings(for: freshReviewRun, on: freshLeaf)?.model == "review-new")
        #expect(await reviewer.requests.first { $0.spec.id == freshLeaf }?.instructions == currentInstructions)
        #expect(await fixture.tightenings().isEmpty)
    }

    private static func policy(review: ReviewLevel = .none, areas: [String: ReviewLevel] = [:],
                               guesswork: Guesswork = .autonomous) -> AgentOSCore.Policy {
        var policy = AgentOSCore.Policy(maxParallelAgents: 2, guesswork: guesswork, avoidOverlappingWork: false)
        policy.review.level = review
        policy.review.areas = areas
        return policy
    }
}
