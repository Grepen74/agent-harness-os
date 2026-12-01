// Expected new API: Participant.benchmark(onBehalfOf: String), a distinct non-human ledger author;
// Reconciler.init(..., benchmarkPerson: String? = nil, aiCreditBudget: Double? = nil).
// Existing Signal, Ledger, WorkingState, AgentRunRecording and LedgerPane APIs supply the observations.
// No GH-172 criterion is source-, documentation- or build-setup-only. Parent reporting/CLI criteria
// are outside this suite; the parent proof covers designed-gate approvals only.
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_172Tests {
    @Test(arguments: [HarnessCommand.breakdown, .go])
    func benchmarkCanAdoptATicketAndOpenItsDesignedGates(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let spec = Self.spec("new-\(command.rawValue)", kind: .composite)
            await fixture.tracker.add(spec)
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            await fixture.tracker.send(command, to: spec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let node = try #require(await fixture.ledger.workingState().node(forTicket: spec.id))
            #expect(node.gates.contains(.breakdown))
            #expect(node.gates.contains(.build) == (command == .go))
            let records = await fixture.ledger.allRecords()
            try Self.expectAccepted(command, ticket: spec.id, in: records)
            let openings = records.filter { if case .gateOpened = $0.event.kind { return true }; return false }
            #expect(openings.count == (command == .go ? 2 : 1))
            for record in openings { Self.expectBenchmarkAuthor(record.event.by) }
        }
    }

    @Test(arguments: [HarnessCommand.breakdown, .build, .go])
    func benchmarkLabelsOpenTheSameGatesAsHumanLabelsWithBenchmarkAttribution(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let spec = try await fixture.seedGateNode(for: command)
            let human = fixture.reconciler()
            await fixture.tracker.send(command, to: spec.id, by: .human("Morgan"))
            try await fixture.round(human)
            let humanNode = try #require(await fixture.ledger.workingState().nodes[spec.id])
            let humanGates = humanNode.gates

            let benchmarkSpec = try await fixture.seedGateNode(for: command, suffix: "-benchmark")
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(command, to: benchmarkSpec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)

            let node = try #require(await fixture.ledger.workingState().nodes[benchmarkSpec.id])
            #expect(node.gates == humanGates)
            let expected: Set<Gate> = command == .go ? [.breakdown, .build] : [command == .build ? .build : .breakdown]
            #expect(expected.isSubset(of: node.gates))
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            try Self.expectAccepted(command, ticket: benchmarkSpec.id, in: records)
            let openings = records.filter { if case .gateOpened = $0.event.kind { return true }; return false }
            #expect(openings.count == expected.count)
            for record in openings { Self.expectBenchmarkAuthor(record.event.by) }
            #expect(await fixture.ledger.verifyChain().isIntact)
            let restored = try await Self.replay(fixture.ledger)
            #expect(await restored.workingState().nodes[benchmarkSpec.id]?.gates == node.gates)
        }
    }

    @Test(arguments: [HarnessCommand.build, .go])
    func benchmarkApprovesAcceptanceTestsWaitingForReview(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let parent = Self.spec("review-parent", kind: .composite)
            var child = Self.spec("review-tests")
            child.parent = parent.id
            try await fixture.seed(parent, kinds: [.phaseChanged(to: .split)])
            try await fixture.seed(child, kinds: [
                .phaseChanged(to: .ready),
                .flagSet(.needsInput, reason: "Review the acceptance tests with harness:build"),
            ])
            let before = await fixture.ledger.workingState()
            #expect(before.status(of: try #require(before.nodes[child.id])) == "Needs input")
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(command, to: parent.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let state = await fixture.ledger.workingState()
            let node = try #require(state.nodes[child.id])
            #expect(node.flags[.needsInput] == nil)
            #expect(state.hasGate(.build, at: child.id))
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            try Self.expectAccepted(command, ticket: parent.id, in: records)
            let approvals = records.filter { record in
                guard record.event.node == child.id else { return false }
                if case .flagCleared(.needsInput) = record.event.kind { return true }
                return false
            }
            #expect(approvals.count == 1)
            for record in approvals { Self.expectBenchmarkAuthor(record.event.by) }
            for record in records {
                if case .gateOpened = record.event.kind { Self.expectBenchmarkAuthor(record.event.by) }
            }
            let restored = try await Self.replay(fixture.ledger)
            #expect(await restored.workingState().nodes[child.id]?.flags[.needsInput] == nil)
        }
    }

    @Test
    func benchmarkBuildApprovesTheExactChangeWaitingInReview() async throws {
        try await Self.withFixture { fixture in
            let spec = Self.spec("change-review")
            try await fixture.seed(spec, kinds: [
                .phaseChanged(to: .landing), .humanReviewRequested(commit: "candidate-172"),
            ])
            let before = await fixture.ledger.workingState()
            #expect(before.status(of: try #require(before.nodes[spec.id])) == "In review")
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(.build, to: spec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let node = try #require(await fixture.ledger.workingState().nodes[spec.id])
            #expect(!node.awaitingHumanReview)
            #expect(node.approvedReviewCommit == "candidate-172")
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            try Self.expectAccepted(.build, ticket: spec.id, in: records)
            let approvals = records.filter {
                if case .humanReviewApproved("candidate-172") = $0.event.kind { return true }
                return false
            }
            #expect(approvals.count == 1)
            for record in approvals { Self.expectBenchmarkAuthor(record.event.by) }
            for record in records {
                if case .gateOpened = record.event.kind { Self.expectBenchmarkAuthor(record.event.by) }
            }
            let restored = try await Self.replay(fixture.ledger)
            #expect(await restored.workingState().nodes[spec.id]?.approvedReviewCommit == "candidate-172")
        }
    }

    @Test(arguments: [HarnessCommand.preview, .retry, .retest, .replan, .updateTest])
    func otherBenchmarkLabelsAreRejectedWithoutAnsweringQuestionsOrChangingFlags(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            var spec = Self.spec("questions", kind: .composite)
            spec.dependsOn = ["EXTERNAL-172"]
            let questions: [AgentQuestion] = [AgentQuestion(question: "Which format?", suggestion: "JSON")]
            try await fixture.seed(spec, kinds: [
                .questionsRaised(role: .decomposer, questions: questions),
                .flagSet(.needsInput, reason: "Which format?"),
                .flagSet(.blocked, reason: "Waiting for an external contract"),
            ])
            await fixture.tracker.addAnswer("Use JSON", to: spec.id)
            let before = try #require(await fixture.ledger.workingState().nodes[spec.id])
            let start = await fixture.ledger.allRecords().count
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            await fixture.tracker.send(command, to: spec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let state = await fixture.ledger.workingState()
            let node = try #require(state.nodes[spec.id])
            #expect(node.gates == before.gates)
            #expect(node.flags == before.flags)
            #expect(node.openQuestions == questions)
            #expect(node.clarifications.isEmpty)
            #expect(state.status(of: node) == "Needs input")
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            let rejection = try #require(records.first {
                if case .signalRejected(_, let rejected, _) = $0.event.kind { return rejected == command }
                return false
            })
            if case .signalRejected(_, _, let reason) = rejection.event.kind {
                #expect(reason.localizedCaseInsensitiveContains("benchmark"))
                for allowed in [HarnessCommand.breakdown, .build, .go] { #expect(reason.contains(allowed.label)) }
            }
            let reply = try #require(await fixture.tracker.replies.last)
            for allowed in [HarnessCommand.breakdown, .build, .go] { #expect(reply.contains(allowed.label)) }
            #expect(!records.contains { record in
                switch record.event.kind {
                case .gateOpened, .flagCleared, .questionsAnswered, .signalAccepted, .humanReviewApproved: true
                default: false
                }
            })
            #expect(await fixture.agents.calls.isEmpty)
        }
    }

    @Test(arguments: [HarnessCommand.breakdown, .build, .go])
    func ordinaryReconcilersRejectBenchmarkLabelsWithTheNamedPersonInTheReply(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let spec = try await fixture.seedGateNode(for: command)
            let runner = fixture.reconciler()
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(command, to: spec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let reason = "Only humans can request harness work; this label was set by benchmark (on behalf of Morgan)."
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            #expect(records.contains {
                if case .signalRejected(_, let rejected, let explanation) = $0.event.kind {
                    return rejected == command && explanation == reason
                }
                return false
            })
            #expect(await fixture.tracker.replies.contains { $0.contains(reason) })
            #expect(!records.contains { if case .gateOpened = $0.event.kind { return true }; return false })
            #expect(await fixture.ledger.workingState().nodes[spec.id]?.gates.isEmpty == true)
        }
    }

    @Test(arguments: [HarnessCommand.breakdown, .build, .go])
    func allowedBenchmarkGatesNeverTurnACommentIntoAnAnswer(command: HarnessCommand) async throws {
        try await Self.withFixture { fixture in
            let spec = Self.spec("open-question", kind: command == .build ? .leaf : .composite)
            let questions: [AgentQuestion] = ["Which format?"]
            try await fixture.seed(spec, kinds: [
                .phaseChanged(to: command == .build ? .ready : .specified),
                .questionsRaised(role: .decomposer, questions: questions),
                .flagSet(.needsInput, reason: "Which format?"),
            ])
            await fixture.tracker.addAnswer("Use JSON", to: spec.id)
            let runner = fixture.reconciler(benchmarkPerson: "Morgan")
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(command, to: spec.id, by: .benchmark(onBehalfOf: "Morgan"))
            try await fixture.round(runner)
            let state = await fixture.ledger.workingState()
            let node = try #require(state.nodes[spec.id])
            #expect(node.openQuestions == questions)
            #expect(node.clarifications.isEmpty)
            #expect(node.flags[.needsInput] != nil)
            #expect(state.status(of: node) == "Needs input")
            #expect(!Array(await fixture.ledger.allRecords().dropFirst(start)).contains {
                if case .questionsAnswered = $0.event.kind { return true }; return false
            })
            try Self.expectAccepted(command, ticket: spec.id,
                                    in: Array(await fixture.ledger.allRecords().dropFirst(start)))
        }
    }

    @Test(arguments: [AgentRole.decomposer, .testAuthor, .implementer, .diagnoser], BudgetCase.allCases)
    func ledgerWideCreditsStopEveryAIRoleAtTheBudgetButNotBelowItOrWithoutABudget(
        role: AgentRole, scenario: BudgetCase
    ) async throws {
        try await Self.withFixture { fixture in
            let runner = fixture.reconciler(aiCreditBudget: scenario.budget, diagnoser: role == .diagnoser)
            try await fixture.seedHistoricalCredits(scenario.credits)
            let spec = try await fixture.seedRole(role)
            let start = await fixture.ledger.allRecords().count
            try await fixture.round(runner)
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            let starts = records.filter {
                if case .runStarted(_, let startedRole) = $0.event.kind { return startedRole == role }
                return false
            }
            #expect(starts.count == (scenario.shouldStart ? 1 : 0))
            #expect(await fixture.agents.calls.contains(spec.id) == scenario.shouldStart)
        }
    }

    @Test(arguments: [AgentRole.decomposer, .testAuthor, .implementer, .diagnoser])
    func alreadyRunningAgentsFinishAndRecordAnOvershootButNoFurtherAIRoleStarts(role: AgentRole) async throws {
        try await Self.withFixture { fixture in
            let runner = fixture.reconciler(aiCreditBudget: 5, parallel: 2, diagnoser: role == .diagnoser)
            try await fixture.seedHistoricalCredits(4.5)
            let first = try await fixture.seedRole(.implementer, suffix: "-first")
            let second = try await fixture.seedRole(.implementer, suffix: "-second")
            let firstControl = Control(credits: [0.25, 0.75])
            let secondControl = Control(credits: [0.5, 1.5])
            await fixture.agents.hold(first.id, at: firstControl)
            await fixture.agents.hold(second.id, at: secondControl)
            defer { firstControl.release.open(); secondControl.release.open() }
            try await fixture.round(runner, waiting: false)
            try await firstControl.entered.wait(for: "first implementer started")
            try await secondControl.entered.wait(for: "second implementer started")
            #expect(await fixture.totalCredits() == 4.5, "Live usage is not yet a durable run cost.")
            firstControl.release.open()
            try await withHangGuard("first run finishes durably") { await runner.waitForAgents(for: [first.id]) }
            #expect(await fixture.totalCredits() == 5.5)
            #expect(await fixture.ledger.workingState().nodes[second.id]?.activeRun != nil)

            let next = try await fixture.seedRole(role, suffix: "-after-budget")
            try await fixture.round(runner, waiting: false)
            #expect(await fixture.ledger.workingState().nodes[next.id]?.activeRun == nil)
            #expect(!(await fixture.agents.calls).contains(next.id))
            secondControl.release.open()
            try await withHangGuard("remaining run finishes durably") { await runner.waitForAgents() }
            #expect(await fixture.totalCredits() == 7.5)
            for spec in [first, second] {
                let records = await fixture.ledger.records(for: spec.id)
                #expect(records.contains { if case .runFinished = $0.event.kind { return true }; return false })
                #expect(records.contains { if case .agentCreditsRecorded = $0.event.kind { return true }; return false })
            }
            try await fixture.round(runner)
            #expect(!(await fixture.agents.calls).contains(next.id))
            #expect(!Array(await fixture.ledger.records(for: next.id)).contains {
                if case .runStarted = $0.event.kind { return true }; return false
            })
            let restored = try await Self.replay(fixture.ledger)
            #expect(await restored.verifyChain().isIntact)
            #expect(await restored.workingState().nodes.values.reduce(0) { $0 + $1.recordedAICredits } == 7.5)
        }
    }

    @Test(arguments: [BudgetCase.reached, .unlimited])
    func theCreditBudgetAlsoStopsPreviewAgentsOutsideTheNodeScheduler(scenario: BudgetCase) async throws {
        try await Self.withFixture { fixture in
            let runner = fixture.reconciler(aiCreditBudget: scenario.budget)
            try await fixture.seedHistoricalCredits(scenario.credits)
            let spec = Self.spec("preview-ticket", kind: .composite)
            await fixture.tracker.add(spec)
            let start = await fixture.ledger.allRecords().count
            await fixture.tracker.send(.preview, to: spec.id, by: .human("Morgan"))
            try await fixture.round(runner)
            let records = Array(await fixture.ledger.allRecords().dropFirst(start))
            let previews = records.filter {
                if case .previewStarted(let ticket, _, _) = $0.event.kind { return ticket == spec.id }
                return false
            }
            #expect(previews.count == (scenario.shouldStart ? 1 : 0))
            #expect(await fixture.agents.calls.isEmpty == !scenario.shouldStart)
        }
    }

    @Test @MainActor
    func theLedgerPaneShowsBenchmarkAttributionRatherThanThePersonsNameAlone() async throws {
        let ledger = try Ledger()
        let model = HarnessViewModel()
        try await ledger.append([LedgerEvent(node: nil, by: .human("Morgan"), kind:
            .signalAccepted(ticket: "GH-172", command: .go, reply: "approved"))])
        await model.refreshLedger(from: ledger)
        let reference = try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1100, height: 650))
        #expect(RenderedUI.shows("Morgan", in: reference), "Verify the existing pane with a known human author.")
        try await ledger.append([LedgerEvent(node: nil, by: .benchmark(onBehalfOf: "Morgan"), kind:
            .signalAccepted(ticket: "GH-172", command: .build, reply: "review approved"))])
        await model.refreshLedger(from: ledger)
        let text = try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1100, height: 650))
        #expect(RenderedUI.shows("benchmark (on behalf of Morgan)", in: text))
    }

    @Test
    func preBenchmarkLedgersStillVerifyAndReplayHumanApprovalsQuestionsAndCredits() async throws {
        let store = InMemoryLedgerStore()
        store.append(try Self.legacyRecords())
        let ledger = try Ledger(store: store)
        #expect(await ledger.verifyChain().isIntact)
        let state = await ledger.workingState()
        let node = try #require(state.nodes["legacy-172"])
        #expect(node.phase == .ready)
        #expect(node.gates == [.breakdown, .build])
        #expect(node.approvedReviewCommit == "old-candidate")
        #expect(!node.awaitingHumanReview)
        #expect(node.openQuestions == ["Which format?"])
        #expect(node.flags[.needsInput] == "Which format?")
        #expect(node.recordedAICredits == 1.5)
        #expect(node.activeRun?.run == "old-active")
        #expect(node.activeRun?.role == .implementer)
        #expect(state.status(of: node) == "Needs input")
        let restored = try await Self.replay(ledger)
        #expect(await restored.verifyChain().isIntact)
        let replayed = try #require(await restored.workingState().nodes[node.id])
        #expect(replayed.gates == node.gates)
        #expect(replayed.phase == node.phase)
        #expect(replayed.flags == node.flags)
        #expect(replayed.openQuestions == node.openQuestions)
        #expect(replayed.approvedReviewCommit == node.approvedReviewCommit)
        #expect(replayed.recordedAICredits == node.recordedAICredits)
        #expect(replayed.activeRun == node.activeRun)
    }
}
