// Expected API: EventKind.requirementWorkflowPinned records the root's Codable workflow settings,
// their canonical SHA-256 fingerprint and a StoredArtifact for the committed review instructions.
// Workspace.committedWorkflowFile(at:) supplies bytes and blob ID from selected main.
// Reconciler.effectivePolicy(for:) resolves pinned workflow options over current safety settings.
// Pin failures leave first-gate requests pending; an unpinned legacy requirement is held until it can be pinned.
// RepositorySession still runs the pinned pipeline when rebuilt with a team for the new pipeline.
// This suite checks recorded model and effort values; GH-258 checks their use at agent and reviewer launch.
import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_256Tests {
    @Test(arguments: [HarnessCommand.breakdown, .go, .build])
    func theFirstRootGatePinsTheWorkflowOnlyOnce(command: HarnessCommand) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.addRoot()
        let config = Configuration()
        let reconciler = try fixture.reconciler(config)
        try await fixture.round(reconciler)
        #expect(await fixture.pins(for: root.id).isEmpty, "A ticket without an open gate is not started.")

        try await fixture.open(command, on: root, using: reconciler)
        let pins = await fixture.pins(for: root.id)

        if command != .go {
            try await fixture.open(command == .build ? .breakdown : .build, on: root, using: reconciler)
        }
        try await fixture.round(reconciler)

        try #require(pins.count == 1, "\(command.label) must pin the root in the first round.")
        let pin = try #require(pins.first)
        try Self.expectSettings(pin.settings, from: config, instructions: Fixture.original)
        #expect(await fixture.pins(for: root.id).map(\.fingerprint) == [pin.fingerprint])
    }

    @Test(arguments: [HarnessCommand.breakdown, .go, .build],
          [Fixture.missingPath, "/docs/review.md", "docs/../review.md"])
    func aFailedPinLeavesTheFirstGateSignalPendingUntilItCanSucceed(command: HarnessCommand, path: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.addRoot()
        let location = try await fixture.makeRepository()
        let runtime = Fixture.WritingRuntime()
        var config = Configuration()
        config.policy.review.instructions = path
        let session = try fixture.session(config, in: location, runtime: runtime)

        await fixture.label(command, on: root)
        let failed = try await fixture.round(session.reconciler)
        let state = await fixture.ledger.workingState()
        #expect(state.nodes[root.id]?.gates.isEmpty == true)
        #expect(await fixture.pins(for: root.id).isEmpty)
        #expect(await fixture.ticket(root)?.labels.contains { $0.name == command.label } == true)
        let problem = path == Fixture.missingPath ? path : "repository-relative"
        #expect(failed.actions.contains { $0.contains(root.ticket) && $0.contains(problem) })

        config.policy.review.instructions = Fixture.originalPath
        let repaired = try fixture.session(config, in: location, runtime: runtime)
        try await fixture.round(repaired.reconciler)
        let gate: Gate = command == .breakdown ? .breakdown : .build
        #expect(await fixture.ledger.workingState().hasGate(gate, at: root.id))
        #expect(await fixture.pins(for: root.id).count == 1)
        #expect(await fixture.ticket(root)?.labels.contains { $0.name == command.label } == false)
    }

    enum WorkflowChange: String, CaseIterable {
        case level, areas, maxRounds, reviewerModel, guesswork, pipeline, agentModel, agentEffort, path, bytes

        func apply(to config: inout Configuration) {
            switch self {
            case .level: config.policy.review.level = .agentAndHuman
            case .areas: config.policy.review.areas["Engine"] = .agent
            case .maxRounds: config.policy.review.maxRounds += 1
            case .reviewerModel: config.policy.review.reviewer.model = "reviewer-alternative"
            case .guesswork: config.policy.guesswork = .ask
            case .pipeline: config.policy.pipeline = .singleOwner
            case .agentModel: config.runs[AgentRole.implementer.rawValue]?.model = "alternative-model"
            case .agentEffort: config.runs[AgentRole.testAuthor.rawValue]?.effort = "low"
            case .path: config.policy.review.instructions = Fixture.otherPath
            case .bytes: break
            }
        }
    }

    @Test(arguments: WorkflowChange.allCases)
    func fingerprintIsStableAcrossRootsAndChangesWithEachWorkflowInput(change: WorkflowChange) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var config = Configuration()
        let initial = try fixture.reconciler(config)
        let first = try await fixture.startRoot(using: initial)
        // Identical semantic settings in an independently constructed session and a different root.
        config.policy.review.areas = ["Storage": .agent, "Engine": .agentAndHuman]
        let same = try await fixture.startRoot(using: fixture.reconciler(config))
        change.apply(to: &config)
        if change == .bytes { try await fixture.changeMainInstructions() }
        let different = try await fixture.startRoot(using: fixture.reconciler(config))

        let before = try #require(await fixture.pins(for: first.id).first)
        let repeated = try #require(await fixture.pins(for: same.id).first)
        let after = try #require(await fixture.pins(for: different.id).first)
        #expect(before.fingerprint == Hashing.sha256(Hashing.canonicalJSON(before.settings)))
        #expect(before.fingerprint == repeated.fingerprint, "The fingerprint must not depend on root or map ordering.")
        #expect(before.fingerprint != after.fingerprint, "\(change.rawValue) is part of the pin fingerprint.")
        try Self.expectSettings(after.settings, from: config,
                                instructions: change == .bytes ? Fixture.replacement : Fixture.original)
    }

    @Test
    func thePinnedInstructionsArtifactContainsTheExactCommittedBytes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.startRoot(using: fixture.reconciler(Configuration()))
        // Read from a reopened file ledger, not the running reconciler.
        let reopened = try Ledger(store: fixture.store)
        #expect(await reopened.verifyChain().isIntact)
        let pin = try #require(await fixture.pins(for: root.id, in: reopened).first)
        let metadata = try #require(pin.settings.reviewInstructions)
        let artifact = try #require(pin.artifact)
        let artifactURL = URL(filePath: artifact.path).standardizedFileURL
        #expect(artifactURL.path.hasPrefix(fixture.artifacts.directory.standardizedFileURL.path + "/"))
        let stored = try Data(contentsOf: artifactURL)
        #expect(stored == Fixture.original)
        #expect(Hashing.sha256(stored) == metadata.sha256)
        #expect(artifact.sha256 == metadata.sha256)
    }

    @Test(arguments: [false, true])
    func catchUpChangesTheLeafWorktreesButNotEitherStagesReviewInstructions(changed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let reconciler = try fixture.reconciler(Configuration())
        let root = try await fixture.startRoot(using: reconciler)
        let first = try await fixture.addLeaf(under: root)
        let second = try await fixture.addLeaf(under: root)
        let branch = fixture.checkout.requirementBranch(for: root.ticket)
        _ = try await fixture.checkout.prepareRequirementBranch(
            for: NodeIdentity(ticketKey: root.ticket, nodeID: root.id), leaves: [first.id, second.id])

        if changed { try await fixture.changeMainInstructions() }
        try await fixture.settle(reconciler)

        let updatedMain = try await fixture.checkout.mainTip()
        #expect(try await fixture.checkout.tip(of: branch) == updatedMain,
                "Exercise reviews after the requirement branch actually catches up.")
        let reviews = await fixture.agents.reviews
        for leaf in [first, second] {
            let requests = reviews.filter { $0.node == leaf.id }
            #expect(requests.contains { $0.stage == .acceptanceTests })
            #expect(requests.contains { $0.stage == .change })
            for request in requests {
                #expect(request.worktreeBytes == (changed ? Fixture.replacement : Fixture.original))
                #expect(Data(request.instructions.utf8) == Fixture.original,
                        "\(leaf.id) \(request.stage.rawValue) review must receive the pinned content.")
            }
        }
    }

    @Test
    func aRescanKeepsOldWorkflowValuesForDescendantsAndStartsNewRootsWithTheNewValues() async throws {
        let fixture = try Fixture(assumptions: true, alternateInstructions: Fixture.alternate)
        defer { fixture.cleanUp() }
        let initial = Configuration()
        let oldRoot = try await fixture.startRoot(using: fixture.reconciler(initial))
        let oldLeaf = try await fixture.addLeaf(under: oldRoot)

        var changed = initial
        changed.policy.review.level = .none
        changed.policy.review.areas = [:]
        changed.policy.review.maxRounds = 1
        changed.policy.review.instructions = Fixture.otherPath
        changed.policy.guesswork = .autonomous
        changed.policy.pipeline = .singleOwner
        let rescanned = try fixture.reconciler(changed)
        let newRoot = try await fixture.startRoot(using: rescanned)
        let newLeaf = try await fixture.addLeaf(under: newRoot)
        try await fixture.settle(rescanned)

        let calls = await fixture.agents.calls
        #expect(calls.contains { $0.node == oldLeaf.id && $0.role == .testAuthor })
        #expect(!calls.contains { $0.node == oldLeaf.id && $0.role == .owner })
        #expect(calls.contains { $0.node == newLeaf.id && $0.role == .owner })
        #expect(!calls.contains { $0.node == newLeaf.id && $0.role == .testAuthor })
        let reviews = await fixture.agents.reviews
        let oldReview = try #require(reviews.first { $0.node == oldLeaf.id && $0.stage == .acceptanceTests },
                "A relay leaf pinned at agent review still gets a reviewer after the level becomes none.")
        #expect(Data(oldReview.instructions.utf8) == Fixture.original)
        let state = await fixture.ledger.workingState()
        #expect(state.nodes[oldLeaf.id]?.flags[.needsInput] != nil, "The older assumption still needs approval.")
        #expect(state.nodes[newLeaf.id]?.phase == .proven, "The autonomous requirement proceeds without approval.")

        let oldEffective = await rescanned.effectivePolicy(for: oldLeaf.id)
        let newEffective = await rescanned.effectivePolicy(for: newLeaf.id)
        #expect(oldEffective.review.level == initial.policy.review.level)
        #expect(oldEffective.review.areas == initial.policy.review.areas)
        #expect(oldEffective.review.maxRounds == initial.policy.review.maxRounds)
        #expect(oldEffective.review.instructions == initial.policy.review.instructions)
        #expect(oldEffective.guesswork == initial.policy.guesswork)
        #expect(oldEffective.pipeline == .relay)
        #expect(newEffective.review.level == .none)
        #expect(newEffective.review.maxRounds == changed.policy.review.maxRounds)
        #expect(newEffective.review.instructions == Fixture.otherPath)
        #expect(newEffective.guesswork == .autonomous)
        #expect(newEffective.pipeline == .singleOwner)
        #expect(await fixture.pins(for: oldRoot.id).count == 1)
        let newPin = try #require(await fixture.pins(for: newRoot.id).first)
        try Self.expectSettings(newPin.settings, from: changed, instructions: Fixture.alternate)
    }

    @Test
    func aRepositorySessionSwitchingToRelayCanStillRunAndReviewAPinnedSingleOwnerLeaf() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let location = try await fixture.makeRepository()
        let runtime = Fixture.WritingRuntime()
        var config = Configuration()
        config.policy.pipeline = .singleOwner
        let initial = try fixture.session(config, in: location, runtime: runtime)
        let oldRoot = try await fixture.startRoot(using: initial.reconciler)
        let oldPin = try #require(await fixture.pins(for: oldRoot.id).first)
        #expect(oldPin.settings.pipeline == .singleOwner)
        let oldLeaf = try await fixture.addLeaf(under: oldRoot)

        config.policy.pipeline = .relay
        config.policy.review.level = .none
        config.policy.review.areas = [:]
        let rescanned = try fixture.session(config, in: location, runtime: runtime)
        let newRoot = try await fixture.startRoot(using: rescanned.reconciler)
        let newLeaf = try await fixture.addLeaf(under: newRoot)
        try await fixture.settle(rescanned.reconciler)

        let nodes = await fixture.ledger.workingState().nodes
        #expect(nodes[oldLeaf.id]?.phase == .proven, "The new session must supply the old pipeline's owner and reviewer.")
        #expect(nodes[newLeaf.id]?.phase == .proven)
        let roles = await runtime.roles
        #expect(roles[oldLeaf.id]?.contains(.owner) == true)
        #expect(roles[oldLeaf.id]?.contains(.implementer) == false)
        #expect(roles[newLeaf.id]?.contains(.implementer) == true)
        #expect(roles[newLeaf.id]?.contains(.owner) == false)
        let testAuthors = await fixture.agents.calls.filter { $0.role == .testAuthor }.map(\.node)
        #expect(!testAuthors.contains(oldLeaf.id))
        #expect(testAuthors.contains(newLeaf.id))
        let reviews = await fixture.agents.reviews
        #expect(reviews.contains { $0.node == oldLeaf.id && $0.stage == .acceptanceTests })
        #expect(reviews.contains { $0.node == oldLeaf.id && $0.stage == .change })
        #expect(!reviews.contains { $0.node == newLeaf.id })
    }

    @Test
    func aRepositorySessionSwitchingToSingleOwnerCanStillRunAndReviewAPinnedRelayLeaf() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let location = try await fixture.makeRepository()
        let runtime = Fixture.WritingRuntime()
        var config = Configuration()
        let initial = try fixture.session(config, in: location, runtime: runtime)
        let root = try await fixture.startRoot(using: initial.reconciler)
        let pin = try #require(await fixture.pins(for: root.id).first)
        #expect(pin.settings.pipeline == .relay)
        let leaf = try await fixture.addLeaf(under: root)

        config.policy.pipeline = .singleOwner
        config.policy.review.level = .none
        config.policy.review.areas = [:]
        let rescanned = try fixture.session(config, in: location, runtime: runtime)
        let newRoot = try await fixture.startRoot(using: rescanned.reconciler)
        let newLeaf = try await fixture.addLeaf(under: newRoot)
        try await fixture.settle(rescanned.reconciler)

        let nodes = await fixture.ledger.workingState().nodes
        #expect(nodes[leaf.id]?.phase == .proven)
        #expect(nodes[newLeaf.id]?.phase == .proven)
        let roles = await runtime.roles
        #expect(roles[leaf.id]?.contains(.implementer) == true)
        #expect(roles[leaf.id]?.contains(.owner) == false)
        #expect(roles[newLeaf.id]?.contains(.owner) == true)
        #expect(roles[newLeaf.id]?.contains(.implementer) == false)
        let testAuthors = await fixture.agents.calls.filter { $0.role == .testAuthor }.map(\.node)
        #expect(testAuthors.contains(leaf.id))
        #expect(!testAuthors.contains(newLeaf.id))
        let reviews = await fixture.agents.reviews
        #expect(reviews.contains { $0.node == leaf.id && $0.stage == .acceptanceTests })
        #expect(reviews.contains { $0.node == leaf.id && $0.stage == .change })
    }

    @Test
    func failedReviewsUseEachRequirementsOwnRoundLimitAfterRescan() async throws {
        let fixture = try Fixture(rejectAcceptanceTests: true)
        defer { fixture.cleanUp() }
        var config = Configuration()
        config.policy.review.maxRounds = 2
        let oldRoot = try await fixture.startRoot(using: fixture.reconciler(config))
        let oldLeaf = try await fixture.addLeaf(under: oldRoot)
        config.policy.review.maxRounds = 1
        let rescanned = try fixture.reconciler(config)
        let newRoot = try await fixture.startRoot(using: rescanned)
        let newLeaf = try await fixture.addLeaf(under: newRoot)
        try await fixture.settle(rescanned)

        let reviews = await fixture.agents.reviews.filter { $0.stage == .acceptanceTests }
        #expect(reviews.filter { $0.node == oldLeaf.id }.count == 2)
        #expect(reviews.filter { $0.node == newLeaf.id }.count == 1)
        let state = await fixture.ledger.workingState()
        for leaf in [oldLeaf, newLeaf] {
            #expect(state.nodes[leaf.id]?.flags[.escalated] != nil)
        }
    }

    @Test
    func theNextRoundAppliesLiveSafetyLimitsPublishingAndCheckCommandsToAnAlreadyStartedRoot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var config = Configuration()
        let root = try await fixture.startRoot(using: fixture.reconciler(config))
        let leaf = try await fixture.addLeaf(under: root)

        config.policy.maxAttempts = 2
        config.policy.maxReworks = 1
        config.policy.maxAgentRuns = 7
        config.policy.maxParallelAgents = 2
        config.policy.avoidOverlappingWork = false
        config.policy.pullRequests = true
        config.policy.protectedPaths = ["ReadOnly/"]
        config.policy.allowedSignals.remove(.preview)
        config.deniedTools = ["fixture-denied-tool"]
        config.timeout = 900
        config.checkCommand = "printf 'GH-256 live check command\\n'"
        let rescanned = try fixture.reconciler(config, runRealCheck: true)
        await fixture.label(.preview, on: root)
        try await fixture.settle(rescanned)

        let effective = await rescanned.effectivePolicy(for: leaf.id)
        #expect(effective.maxAttempts == 2)
        #expect(effective.maxReworks == 1)
        #expect(effective.maxAgentRuns == 7)
        #expect(effective.maxParallelAgents == 2)
        #expect(!effective.avoidOverlappingWork)
        #expect(effective.pullRequests)
        #expect(effective.protectedPathViolations(["ReadOnly/Content.swift"]) == ["ReadOnly/Content.swift"])
        #expect(!effective.allowedSignals.contains(.preview))
        #expect(await fixture.checkout.publishingRequests.contains(true))
        let records = await fixture.ledger.allRecords()
        #expect(records.contains {
            if case .signalRejected(root.ticket, .preview, _) = $0.event.kind { return true }
            return false
        })
        let parts = try #require(records.compactMap { record -> RunConfigurationParts? in
            guard record.event.node == leaf.id,
                  case .runConfigurationRecorded(_, _, let parts) = record.event.kind else { return nil }
            return parts
        }.first, "A leaf of the running requirement must start under the new live configuration.")
        let json = try #require(JSONSerialization.jsonObject(with: Data(parts.effectivePolicyJSON.utf8))
            as? [String: Any])
        let limits = try #require(json["limits"] as? [String: Any])
        let timeouts = try #require(limits["agentTimeouts"] as? [String: Int])
        #expect(json["deniedTools"] as? [String] == config.deniedTools)
        #expect(timeouts["implementer"] == config.timeout)
        let state = await fixture.ledger.workingState()
        let evidence = try #require(state.nodes[leaf.id]?.evidence)
        let log = try #require(evidence.first)
        #expect(try String(contentsOfFile: log.artifactPath, encoding: .utf8)
            .split(separator: "\n").contains("GH-256 live check command"))
    }

    @Test
    func anOpenGateInAPreUpgradeLedgerReplaysAndPinsExactlyOnceOnTheFirstRound() async throws {
        let fixture = try Fixture(legacy: Self.legacyLedger)
        defer { fixture.cleanUp() }
        let before = await fixture.ledger.workingState()
        let root = try #require(before.node(forTicket: "OLD-1"))
        let leaf = try #require(before.node(forTicket: "OLD-2"))
        #expect(await fixture.ledger.verifyChain().isIntact)
        #expect(root.children.contains(leaf.id))
        #expect(before.hasGate(.build, at: leaf.id))
        #expect(leaf.testsDigest == "legacy-tests")
        #expect(leaf.phase == .building)
        #expect(await fixture.pins(for: root.id).isEmpty)

        var upgraded = Configuration()
        upgraded.policy.review.maxRounds = 4
        upgraded.policy.review.instructions = Fixture.otherPath
        try await fixture.round(fixture.reconciler(upgraded))
        let initialPin = try #require(await fixture.pins(for: root.id).first)
        try Self.expectSettings(initialPin.settings, from: upgraded, instructions: Fixture.original)

        try await fixture.round(fixture.reconciler(Configuration()))
        let reopened = try Ledger(store: fixture.store)
        #expect(await reopened.verifyChain().isIntact)
        #expect(await fixture.pins(for: root.id, in: reopened).map(\.fingerprint) == [initialPin.fingerprint])
        let replayed = await reopened.workingState()
        #expect(replayed.hasGate(.build, at: leaf.id))
        #expect(replayed.nodes[leaf.id]?.testsDigest == leaf.testsDigest)
        #expect(replayed.nodes[leaf.id]?.phase == leaf.phase)
    }

    @Test
    func missingInstructionsHoldOnlyTheLegacyRequirementUntilMainContainsTheFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var config = Configuration()
        let control = try await fixture.startRoot(using: fixture.reconciler(config))
        let controlLeaf = try await fixture.addLeaf(under: control)
        let root = try await fixture.addRoot()
        let leaf = try await fixture.addLeaf(under: root)
        try await fixture.record([.gateOpened(.build)], on: root)
        config.policy.review.instructions = Fixture.missingPath
        let upgraded = try fixture.reconciler(config)

        try await fixture.round(upgraded)
        let failed = await fixture.ledger.workingState()
        let affected = try #require(failed.nodes[leaf.id])
        let unaffected = try #require(failed.nodes[controlLeaf.id])
        #expect(failed.hasGate(.build, at: leaf.id))
        #expect(await fixture.pins(for: root.id).isEmpty)
        #expect(failed.nodes[root.id]?.flags[.escalated]?.contains(Fixture.missingPath) == true)
        #expect(failed.nodes[leaf.id]?.flags[.escalated] == nil)
        #expect(failed.nodes[control.id]?.flags[.escalated] == nil)
        #expect(await fixture.ticket(root)?.comments.contains { $0.text.contains(Fixture.missingPath) } == true)
        #expect(await fixture.ticket(control)?.comments.contains { $0.text.contains(Fixture.missingPath) } == false)
        #expect(await upgraded.requirementIsHeld(affected, in: failed))
        #expect(!(await upgraded.requirementIsHeld(unaffected, in: failed)))
        #expect(await fixture.agents.calls.allSatisfy { $0.node != leaf.id })

        try await fixture.changeMainInstructions(at: Fixture.missingPath)
        try await fixture.round(upgraded)
        let pin = try #require(await fixture.pins(for: root.id).first)
        try Self.expectSettings(pin.settings, from: config, instructions: Fixture.replacement)
        let recovered = await fixture.ledger.workingState()
        #expect(recovered.nodes[root.id]?.flags[.escalated] == nil)
        let resumed = try #require(recovered.nodes[leaf.id])
        #expect(!(await upgraded.requirementIsHeld(resumed, in: recovered)))
        try await fixture.settle(upgraded)
        #expect(await fixture.ledger.workingState().nodes[leaf.id]?.phase == .proven)
        #expect(await fixture.pins(for: root.id).map(\.fingerprint) == [pin.fingerprint])
    }

    @Test(arguments: [false, true])
    func aProvenOrClosedLegacyRequirementIsNeitherPinnedNorHeld(closed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let root = try await fixture.addRoot()
        try await fixture.record([.gateOpened(.build), closed ? .ticketClosed : .phaseChanged(to: .proven)], on: root)
        let upgraded = try fixture.reconciler(Configuration(), closedTicket: closed ? root.ticket : nil)

        try await fixture.round(upgraded)

        let state = await fixture.ledger.workingState()
        let finished = try #require(state.nodes[root.id])
        #expect(finished.ticketClosed == closed)
        if !closed { #expect(finished.phase == .proven) }
        #expect(state.hasGate(.build, at: root.id))
        #expect(await fixture.pins(for: root.id).isEmpty)
        #expect(finished.flags[.escalated] == nil)
        #expect(!(await upgraded.requirementIsHeld(finished, in: state)))
    }

    private static func expectSettings(_ pin: RequirementWorkflowSettings, from expected: Configuration,
                                       instructions: Data) throws {
        #expect(pin.reviewLevel == expected.policy.review.level)
        #expect(pin.reviewAreas == expected.policy.review.areas)
        #expect(pin.reviewMaxRounds == expected.policy.review.maxRounds)
        #expect(pin.reviewerModel == expected.policy.review.reviewer.model)
        #expect(pin.guesswork == expected.policy.guesswork)
        #expect(pin.pipeline == expected.policy.pipeline)
        #expect(pin.agentRuns == expected.runs)
        let document = try #require(pin.reviewInstructions)
        #expect(document.path == expected.policy.review.instructions)
        #expect(document.blobID == Fixture.gitBlobID(instructions))
        #expect(document.sha256 == Hashing.sha256(instructions))
    }
}
