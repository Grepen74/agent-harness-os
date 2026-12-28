// API: Reconciler consumes harness:repin through normal tracker intake. The root's
// EventKind.requirementWorkflowPinned(settings:fingerprint:reviewInstructionsArtifact:)
// uses LedgerEvent.by for the requesting human. Workspace.committedWorkflowFile(at:)
// supplies the current committed blob and bytes, independently of a leaf's checkout.
// All six criteria are observable through the tracker, ledger, artifacts, or agent requests.

import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_259Tests {
    @Test func repinRecordsCurrentSettingsAndCommittedInstructionsUnderTheRequestingHuman() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let before = await f.pins(in: f.ledger)

        var current = Profile.current.policy
        current.pipeline = .singleOwner
        try await f.repin(root, using: f.reconciler(.current, policy: current))

        let replayed = try Ledger(store: f.store)
        #expect(await replayed.verifyChain().problem == nil)
        let added = await f.pins(in: replayed).filter { pin in
            !before.contains { $0.event.id == pin.event.id }
        }
        try #require(added.count == 1, "The signal must add one durable pin, not merely acknowledge repin.")
        let pin = added[0]
        let event = pin.event
        let settings = pin.settings
        #expect(event.node == root.id)
        #expect(event.by == Fixture.requester)
        let original = try #require(before.first { $0.event.node == root.id })
        #expect(!pin.fingerprint.isEmpty)
        #expect(pin.fingerprint != original.fingerprint)
        #expect(settings.reviewLevel == current.review.level)
        #expect(settings.reviewAreas == current.review.areas)
        #expect(settings.reviewMaxRounds == current.review.maxRounds)
        #expect(settings.reviewerModel == current.review.reviewer.model)
        #expect(settings.guesswork == current.guesswork)
        #expect(settings.pipeline == current.pipeline)
        #expect(settings.leafTestLayout == current.leafTestLayout)
        for role in Profile.roles {
            #expect(settings.agentRuns[role.rawValue] == Profile.current.settings(for: role))
        }
        let document = try #require(settings.reviewInstructions)
        #expect(document.path == current.review.instructions)
        #expect(document.blobID == Profile.current.blobID)
        #expect(document.sha256 == Hashing.sha256(Profile.current.instructions))
        let artifact = try #require(pin.artifact)
        let url = URL(filePath: artifact.path).standardizedFileURL
        #expect(url.path.hasPrefix(f.artifacts.directory.standardizedFileURL.path + "/"))
        #expect(artifact.sha256 == document.sha256)
        #expect(try Data(contentsOf: url) == Profile.current.instructions)
    }

    @Test func repinKeepsTheLandedCommitLockedTestsOpenGatesAndGivenReviewApproval() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let landed = try await f.leaf(under: root, title: "Already delivered")
        try await f.record([.landed(commit: "landed-before-repin"), .phaseChanged(to: .proven)], on: landed)
        let approved = try await f.leaf(under: root, title: "Approved and waiting to land")
        try await f.queue(approved)
        f.checkout.landingHold.node.withLock { $0 = approved.id }
        let candidate = f.checkout.candidate(for: approved.id)
        try await f.record([.reviewRecorded(ReviewRecord(stage: .change,
                                                          result: ReviewResult(passed: true, findings: []),
                                                          commit: candidate, uiEvidence: nil)),
                            .humanReviewRequested(commit: candidate)], on: approved)
        let old = f.reconciler(.original)
        await f.tracker.addLabel("harness:build", to: root.ticket, by: Fixture.starter)
        try await f.round(old)
        let digest = try #require(try await f.node(approved).testsDigest)
        try #require(try await f.node(approved).approvedReviewCommit == candidate)
        try #require(try await f.node(root).gates.isSuperset(of: [.breakdown, .build]))

        try await f.repin(root, using: f.reconciler(.current))

        let state = await f.ledger.workingState()
        #expect(state.nodes[landed.id]?.phase == .proven)
        #expect(state.nodes[landed.id]?.landedCommit == "landed-before-repin")
        #expect(state.nodes[approved.id]?.testsDigest == digest)
        #expect(state.nodes[root.id]?.gates.isSuperset(of: [.breakdown, .build]) == true)
        #expect(state.hasGate(.build, at: approved.id))
        #expect(state.nodes[approved.id]?.approvedReviewCommit == candidate)
        #expect(state.nodes[approved.id]?.awaitingHumanReview == false)
    }

    @Test func aReviewAfterRepinGetsCurrentCommittedInstructionsAndNoLongerNeedsHumanApproval() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let before = try await f.leaf(under: root, title: "Reviewed before repin")
        let after = try await f.leaf(under: root, title: "Reviewed after repin")
        let current = f.reconciler(.current)
        try await f.queue(before)
        try await f.rounds(until: { try await f.node(before).awaitingHumanReview }, using: current)
        let control = try #require(await f.reviewer.requests.first {
            $0.spec.id == before.id && $0.stage == .change
        }, "The pre-repin change must have reached the reviewer.")
        let requiredHuman = try await f.node(before).awaitingHumanReview

        try await f.repin(root, using: current)
        try await f.queue(after)
        try await f.rounds(until: { try await f.node(after).landedCommit != nil }, using: current)

        #expect(Data(control.instructions.utf8) == Profile.original.instructions)
        #expect(requiredHuman, "Reloading weaker settings before repin must not drop the human review.")
        let request = try #require(await f.reviewer.requests.first {
            $0.spec.id == after.id && $0.stage == .change
        }, "The new level still requires an agent review.")
        #expect(Data(request.instructions.utf8) == Profile.current.instructions)
        let state = try await f.node(after)
        #expect(state.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(!state.awaitingHumanReview)
        #expect(state.landedCommit != nil, "The new agent-only level must allow landing without a human approval.")
    }

    @Test func theNextImplementerStartsWithItsNewRoleModelAndEffort() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let before = try await f.leaf(under: root, title: "Built after reload, before repin")
        let leaf = try await f.leaf(under: root, title: "Built after repin")
        let current = f.reconciler(.current)
        await f.tracker.addLabel("harness:build", to: before.ticket, by: Fixture.starter)
        let beforeDirectory = f.checkout.worktree(for: before.id)
        try await f.rounds(until: { await f.runtime.requests.contains { $0.workingDirectory == beforeDirectory } },
                           using: current)
        let control = try #require(await f.runtime.requests.first { $0.workingDirectory == beforeDirectory })

        try await f.repin(root, using: current)
        await f.tracker.addLabel("harness:build", to: leaf.ticket, by: Fixture.starter)
        let directory = f.checkout.worktree(for: leaf.id)
        try await f.rounds(until: { await f.runtime.requests.contains { $0.workingDirectory == directory } },
                           using: current)

        let request = try #require(await f.runtime.requests.first { $0.workingDirectory == directory })
        let settings = try #require(Profile.current.settings(for: .implementer))
        #expect(control.model == Profile.original.settings(for: .implementer)?.model,
                "Reload alone must not change the implementer's pinned model.")
        #expect(request.model == settings.model)
        #expect(request.effort?.rawValue == settings.effort)
    }

    @Test func repinRefusesWhileAGrandchildAgentIsRunningAndDoesNotStopIt() async throws {
        let f = try Fixture(holdImplementer: true)
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let parent = try await f.adopt(title: "Intermediate ticket", under: root, split: true)
        let leaf = try await f.leaf(under: parent, title: "Running implementer")
        let current = f.reconciler(.current)
        await f.tracker.addLabel("harness:build", to: leaf.ticket, by: Fixture.starter)
        do {
            try await f.round(current, waitForAgents: false)
            try await f.runtime.entered.wait(for: "the grandchild implementer to reach its runtime")
            let active = try #require(try await f.node(leaf).activeRun)
            let link = "[\(try await f.node(leaf).displayName)](\(f.checkout.worktree(for: leaf.id).absoluteString))"
            let expected = "An agent is still running on \(link). Wait for it to finish, then add harness:repin."

            try await f.refuseRepin(on: root, using: current, waitForAgents: false) { $0.contains(expected) }
            #expect(try await f.node(leaf).activeRun?.run == active.run)
            #expect(!f.runtime.release.isOpen)
        } catch {
            f.runtime.release.open()
            try await withHangGuard("stop the held fixture run") { await current.shutdown(reason: "Fixture cleanup") }
            throw error
        }
        f.runtime.release.open()
        try await withHangGuard("finish the held fixture run") { await current.waitForAgents() }
    }

    @Test(arguments: [false, true])
    func repinRefusesTicketsThatAreUnadoptedOrHaveNoOpenGate(adopted: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let target = try await f.adopt(title: "Not started", adopted: adopted)
        let state = await f.ledger.workingState()
        if adopted {
            let node = try #require(state.nodes[target.id])
            try #require(node.gates.isEmpty)
        } else {
            try #require(state.node(forTicket: target.ticket) == nil)
        }

        try await f.refuseRepin(on: target, using: f.reconciler(.current)) { reply in
            let reason = reply.lowercased()
            return adopted ? reason.contains("gate") || reason.contains("not started") || reason.contains("hasn't started")
                           : reason.contains("not adopted") || reason.contains("isn't adopted")
        }
    }

    @Test func repinOnADescendantNamesTheRequirementRootInsteadOfTheImmediateParent() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let root = try await f.startedRequirement()
        let parent = try await f.adopt(title: "Intermediate ticket", under: root, split: true)
        let child = try await f.leaf(under: parent, title: "Grandchild ticket")

        try await f.refuseRepin(on: child, using: f.reconciler(.current)) {
            $0.contains(root.ticket) && !$0.contains(parent.ticket)
        }
    }
}
