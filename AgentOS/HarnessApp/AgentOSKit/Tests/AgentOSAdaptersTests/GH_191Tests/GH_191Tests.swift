// API: Workspace.usesPerRequirementBranches: Bool is available before branch preparation.
// Reconciler.runRound observes it without changing EventKind.overlapHoldStarted/Ended
// (waitingFor: NodeID, paths: [String], components: [String]) or tracker hold explanations.
// AC6 is reviewed in docs/real-repo-mode.md: same-requirement holds, shared-branch
// holds across roots, and cross-requirement conflicts handled at catch-up with main.

import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_191Tests {
    enum Match: CaseIterable, Sendable {
        case paths, components

        var blockerPaths: [String] { self == .paths ? ["Sources/Engine/OldPrediction.swift"] : [] }
        var actualFiles: [String]? { self == .paths ? ["Sources/Engine/Planner.swift"] : nil }
        var leafPaths: [String] { ["Sources/Engine/"] }
        var blockerTouches: [String] { ["Engine", "Storage", "BlockerOnly"] }
        var leafTouches: [String] { ["Engine", "Storage", "LeafOnly"] }

        func hold(waitingFor blocker: NodeID) -> OverlapHold {
            OverlapHold(waitingFor: blocker, paths: actualFiles ?? [],
                        components: self == .components ? ["Engine", "Storage"] : [])
        }

        func legacyHold(waitingFor blocker: NodeID) -> OverlapHold {
            OverlapHold(waitingFor: blocker, paths: self == .paths ? ["Sources/Engine/BeforeMove.swift"] : [],
                        components: self == .components ? ["Engine", "OldComponent"] : [])
        }
    }

    @Test("The real-repo and simulator workspaces advertise requirement branches before any are prepared")
    func requirementBranchAdaptersAdvertiseTheirLandingScope() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "GH191-\(UUID().uuidString)")
        let config = RepoConfig(test: .init(command: "swift test"),
                                leafTests: .init(target: "AcceptanceTests", folder: "Tests"))
        let repository: any Workspace = try RepositoryWorkspace(
            root: url, storage: url, config: config, landingBranch: "main", defaultBranch: "main")
        let simulator: any Workspace = SimulationWorkspace(root: url)
        #expect(repository.usesPerRequirementBranches)
        #expect(simulator.usesPerRequirementBranches)
    }

    @Test("Same-root checking, review and landing still hold leaves under different parents",
          arguments: Match.allCases, BlockerProgress.allCases)
    func sameRequirementHoldsAcrossNestedParents(match: Match, progress: BlockerProgress) async throws {
        try await Self.withFixture(perRequirement: true) { f in
            let root = try await f.split()
            let blockerParent = try await f.split(under: root)
            let leafParent = try await f.split(under: root)
            let blocker = try await f.blockingLeaf(under: blockerParent, match: match, progress: progress)
            let leaf = try await f.ready(under: leafParent, match: match)

            try await f.round()

            let hold = match.hold(waitingFor: blocker)
            #expect(await f.transitions(for: leaf) == [.started(hold)])
            #expect(await f.ledger.workingState().nodes[leaf]?.overlapHold == hold)
            #expect(await f.buildRuns(for: leaf).isEmpty)
            try await f.expectHoldComment(on: leaf, naming: hold)
        }
    }

    @Test("A shared landing branch still holds across standalone roots and resumes after the blocker lands",
          arguments: Match.allCases)
    func sharedWorkspaceHoldsAcrossRequirementRoots(match: Match) async throws {
        try await Self.withFixture(perRequirement: false) { f in
            let blocker = try await f.blockingLeaf(match: match)
            let leaf = try await f.ready(match: match)
            let hold = match.hold(waitingFor: blocker)

            try await f.round()

            #expect(await f.transitions(for: leaf) == [.started(hold)])
            #expect(await f.buildRuns(for: leaf).isEmpty)
            try await f.expectHoldComment(on: leaf, naming: hold)

            try await f.record(blocker, [.landed(commit: "landed"), .phaseChanged(to: .proven)])
            try await f.round()

            #expect(await f.transitions(for: leaf) == [.started(hold), .ended(hold)])
            #expect(await f.buildRuns(for: leaf).count == 1)
            #expect(await f.ledger.workingState().nodes[leaf]?.lastSubmission != nil)
        }
    }

    enum Scheduling: CaseIterable, Sendable {
        case freeSlotWithPathOverlap, freeSlotWithComponentOverlap, noFreeSlot, unfinishedDependency, sameRequirement
    }

    @Test("A running build holds a same-root leaf but does not delay an otherwise runnable leaf on another root",
          arguments: Scheduling.allCases)
    func crossRequirementOverlapDoesNotDelayRunnableWork(scheduling: Scheduling) async throws {
        try await Self.withFixture(perRequirement: true, slots: scheduling == .noFreeSlot ? 1 : 2) { f in
            let root = scheduling == .sameRequirement ? try await f.split() : nil
            let blockerPaths = scheduling == .freeSlotWithComponentOverlap ? [] : Match.paths.actualFiles
            let blocker = try await f.ready(under: root, paths: blockerPaths)
            let barrier = BuildBarrier()
            await f.implementer.pause(blocker, at: barrier)
            defer { barrier.release.open() }
            try await f.round(waitForAgents: false)
            try await barrier.entered.wait(for: "the first requirement's implementer to enter")
            let blockerRun = try #require(await f.ledger.workingState().nodes[blocker]?.activeRun?.run)

            let leaf = try await f.ready(under: root, dependsOn: scheduling == .unfinishedDependency ? [blocker] : [])
            try await f.round(waitForAgents: false)
            // Wait only for this leaf's step, if it was scheduled; the blocker cannot finish yet.
            try await withHangGuard("the second requirement's scheduled step") {
                await f.reconciler.waitForAgents(for: [leaf])
            }

            let state = await f.ledger.workingState()
            #expect(state.nodes[blocker]?.phase == .building)
            #expect(state.nodes[blocker]?.activeRun?.run == blockerRun)
            if scheduling == .sameRequirement {
                let hold = Match.paths.hold(waitingFor: blocker)
                #expect(await f.transitions(for: leaf) == [.started(hold)])
                #expect(await f.buildRuns(for: leaf).isEmpty)
                try await f.expectHoldComment(on: leaf, naming: hold)
                return
            }
            #expect(await f.transitions(for: leaf).isEmpty, "A foreign root must not start an overlap hold")
            #expect(await f.holdComments(on: leaf).isEmpty, "A foreign root must not generate a hold comment")
            if scheduling == .freeSlotWithPathOverlap || scheduling == .freeSlotWithComponentOverlap {
                #expect(await f.buildRuns(for: leaf).count == 1, "The free slot must be used while the blocker is still building")
                #expect(state.nodes[leaf]?.lastSubmission != nil)
            } else {
                #expect(await f.buildRuns(for: leaf).isEmpty)
            }
        }
    }

    @Test("The earliest eligible overlap in the same requirement wins, not an earlier foreign or inactive overlap")
    func firstEligibleBlockerAfterRootFilterIsNamed() async throws {
        try await Self.withFixture(perRequirement: true) { f in
            let foreign = try await f.blockingLeaf()
            let root = try await f.split()
            let inactive = try await f.blockingLeaf(under: root)
            try await f.record(inactive, [.flagSet(.needsInput, reason: "Waiting for a person")])
            // The later node has the earlier ticket key, so sorting by ID cannot pass this test.
            let laterTicket = await f.createTicket(under: root)
            let first = try await f.blockingLeaf(under: root)
            let later = try await f.blockingLeaf(under: root, ticket: laterTicket)
            let leaf = try await f.ready(under: root)

            try await f.round()

            let hold = Match.paths.hold(waitingFor: first)
            #expect(await f.transitions(for: leaf) == [.started(hold)])
            let comment = try await f.expectHoldComment(on: leaf, naming: hold)
            for other in [foreign, inactive, later] {
                #expect(!comment.contains(f.ticketKey(for: other)))
            }
        }
    }

    @Test("On the first round, a replayed cross-root hold ends with its original payload and is replaced or work starts",
          arguments: Match.allCases, [false, true])
    func replayedCrossRootHoldEndsOnNextRound(match: Match, hasReplacement: Bool) async throws {
        try await Self.withFixture(perRequirement: true) { f in
            let crossRoot = try await f.blockingLeaf(match: match)
            let root = try await f.split()
            let replacement = hasReplacement ? try await f.blockingLeaf(under: root, match: match) : nil
            let leaf = try await f.ready(under: root, match: match)
            let oldHold = match.legacyHold(waitingFor: crossRoot)
            let reopened = try await f.reopenWithLegacyHold(on: leaf, hold: oldHold)
            let chain = await reopened.verifyChain()
            try #require(chain.isIntact, "The pre-change overlap record must still verify: \(chain.problem?.reason ?? "")")
            try #require(await reopened.workingState().nodes[leaf]?.overlapHold == oldHold)

            try await f.round(using: f.makeReconciler(ledger: reopened))

            let replayed = try Ledger(store: f.store)
            #expect(await replayed.verifyChain().isIntact)
            let state = await replayed.workingState()
            #expect(state.nodes[crossRoot]?.awaitingHumanReview == true, "The original blocker did not finish")
            let transitions = await f.transitions(for: leaf, in: replayed)
            if let replacement {
                let newHold = match.hold(waitingFor: replacement)
                #expect(transitions == [.started(oldHold), .ended(oldHold), .started(newHold)])
                #expect(state.nodes[leaf]?.overlapHold == newHold)
                #expect(state.nodes[leaf]?.phase == .ready)
                #expect(await f.buildRuns(for: leaf, in: replayed).isEmpty)
                try await f.expectHoldComment(on: leaf, naming: newHold)
            } else {
                #expect(transitions == [.started(oldHold), .ended(oldHold)])
                #expect(state.nodes[leaf]?.overlapHold == nil)
                #expect(await f.buildRuns(for: leaf, in: replayed).count == 1)
                #expect(await f.holdComments(on: leaf).isEmpty, "Do not repost an obsolete hold")
            }
        }
    }
}
