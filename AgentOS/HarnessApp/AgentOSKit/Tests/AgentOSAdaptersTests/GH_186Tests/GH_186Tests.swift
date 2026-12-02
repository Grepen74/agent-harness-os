// API: Set Policy.pipeline to .singleOwner and supply an AgentTeam.owner (Owner.own(_:) takes
// an AgentTask and returns an AgentReport). AgentTeam.scripted supports the same pipeline and
// honors sim:ask. Decisions are visible in tracker tickets, owner tasks, and the ledger projection.

import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_186Tests {
    @Test(arguments: [Guesswork.assumeAndReport, .autonomous])
    func anUnsettledOwnerQuestionStopsWorkAndIsPostedOnTheTicket(guesswork: Guesswork) async throws {
        let owner = RecordingOwner(report: AgentReport(questions: [AgentQuestion(question: Self.question)]))
        let fixture = try await Fixture(guesswork: guesswork, owner: owner)
        defer { fixture.cleanUp() }

        try await fixture.signal(.go)
        #expect(await fixture.ticket()?.status == "Needs input")
        #expect(await fixture.posted(Self.question))
        let node = try await fixture.node()
        let started = await fixture.startedRuns(for: node.id)
        #expect(started.last?.role.rawValue == "owner")
        #expect(await owner.tasks.count == 1)

        try await fixture.signal(.retry) // A signal without an answer must not start work.
        #expect(await fixture.ticket()?.status == "Needs input")
        #expect(await fixture.startedRuns(for: node.id) == started)
        #expect(await owner.tasks.count == 1)
    }

    @Test func theNextOwnerTaskIncludesThePersonsAnswerAfterRetry() async throws {
        let owner = RecordingOwner(report: AgentReport(questions: [AgentQuestion(question: Self.question)]))
        let fixture = try await Fixture(guesswork: .assumeAndReport, owner: owner)
        defer { fixture.cleanUp() }

        try await fixture.signal(.go)
        let first = try #require(await owner.tasks.first, "The initial owner run should ask the question")
        #expect(first.clarifications.isEmpty)

        await fixture.comment(Self.answer)
        try await fixture.signal(.retry)
        let next = try #require(await owner.tasks.dropFirst().first, "Retry should start the owner with the answer")
        #expect(next.clarifications.contains(Clarification(questions: [Self.question], answer: Self.answer)))
    }

    @Test func assumptionsArePostedAndKeepTheReviewedLeafOutOfTheLandingQueue() async throws {
        let owner = RecordingOwner(report: AgentReport(assumptions: [Self.assumption]))
        let fixture = try await Fixture(guesswork: .assumeAndReport, owner: owner)
        defer { fixture.cleanUp() }

        try await fixture.signal(.go)
        let state = await fixture.sim.ledger.workingState()
        let node = try #require(state.node(forTicket: fixture.key))
        #expect(node.reviews.contains { $0.stage == .change && $0.result.passed })
        #expect(await fixture.ticket()?.status == "Needs input")
        #expect(state.attentionList.contains {
            $0.node.id == node.id && $0.flag == .needsInput && $0.reason.contains(HarnessCommand.build.label)
        })
        #expect(await fixture.posted(Self.assumption))
        #expect(!state.landingQueue.contains { $0.id == node.id })
        #expect(node.landedCommit == nil)
    }

    @Test func buildLandsTheReviewedAssumedChangeWithoutStartingAnotherAgent() async throws {
        let owner = RecordingOwner(report: AgentReport(assumptions: [Self.assumption]))
        let reviewer = ApprovingReviewer()
        let fixture = try await Fixture(guesswork: .assumeAndReport, owner: owner, reviewer: reviewer)
        defer { fixture.cleanUp() }

        try await fixture.signal(.go)
        let waiting = try await fixture.node()
        try #require(waiting.reviews.contains { $0.stage == .change && $0.result.passed },
                     "There must be a passing change review before approval")
        try #require(await fixture.ticket()?.status == "Needs input",
                     "The reviewed assumptions must wait for harness:build")
        let agentRuns = await fixture.startedRuns(for: waiting.id).filter { $0.role != .verifier }
        let reviewCount = await reviewer.reviewCount
        let ownerCount = await owner.tasks.count

        try await fixture.signal(.build)
        let landed = try await fixture.node()
        #expect(landed.phase == .proven)
        #expect(landed.landedCommit != nil)
        #expect(landed.flags[.needsInput] == nil)
        // Landing checks still run; neither the owner nor the independent reviewer runs again.
        #expect(await fixture.startedRuns(for: landed.id).filter { $0.role != .verifier } == agentRuns)
        #expect(await owner.tasks.count == ownerCount)
        #expect(await reviewer.reviewCount == reviewCount)
    }

    @Test func autonomousOwnerAssumptionsArePostedWithoutRequiringBuildApproval() async throws {
        let owner = RecordingOwner(report: AgentReport(assumptions: [Self.assumption]))
        let fixture = try await Fixture(guesswork: .autonomous, owner: owner)
        defer { fixture.cleanUp() }

        try await fixture.signal(.go)
        #expect(await fixture.posted(Self.assumption))
        let landed = try await fixture.node()
        #expect(landed.phase == .proven)
        #expect(landed.landedCommit != nil)
        #expect(landed.flags[.needsInput] == nil)
    }

    @Test func scriptedSimAskStopsTheOwnerUntilAnAnswerAndRetryProveTheLeaf() async throws {
        let fixture = try await Fixture(guesswork: .assumeAndReport)
        defer { fixture.cleanUp() }
        await fixture.sim.tracker.addLabel("sim:ask", to: fixture.key, by: Self.person)

        try await fixture.signal(.go)
        let waiting = try await fixture.node()
        #expect(await fixture.ticket()?.status == "Needs input")
        let started = await fixture.startedRuns(for: waiting.id)
        #expect(started.last?.role.rawValue == "owner")
        let question = try #require(waiting.openQuestions.first)
        #expect(await fixture.posted(question.question))

        await fixture.comment(Self.answer)
        try await fixture.signal(.retry)
        let proven = try await fixture.node()
        #expect(proven.phase == .proven)
        #expect(proven.landedCommit != nil)
        #expect(proven.flags[.needsInput] == nil)
    }

    private static let person = Participant.human("Alice")
    private static let question = "Which screen should show the greeting?"
    private static let answer = "Show the greeting on the start screen."
    private static let assumption = "Use one greeting for all users."

    private actor RecordingOwner: Owner {
        let report: AgentReport
        private(set) var tasks: [AgentTask] = []

        init(report: AgentReport) { self.report = report }

        func own(_ task: AgentTask) async throws -> AgentReport {
            tasks.append(task)
            if !report.questions.isEmpty && task.clarifications.isEmpty { return report }
            _ = try await ScriptedTestAuthor().writeAcceptanceTests(task)
            _ = try await ScriptedImplementer().implement(task)
            return AgentReport(assumptions: report.assumptions)
        }
    }

    private actor ApprovingReviewer: Reviewer {
        private(set) var reviewCount = 0

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            reviewCount += 1
            return ReviewResult(passed: true, findings: [])
        }
    }

    private struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Checks passed", log: "Checks passed")
        }
    }

    private struct StartedRun: Equatable {
        let id: RunID
        let role: AgentRole
    }

    private struct Fixture {
        let sim: Simulation
        let reconciler: Reconciler
        let key: String

        init(guesswork: Guesswork, owner: RecordingOwner? = nil,
             reviewer: ApprovingReviewer = ApprovingReviewer()) async throws {
            var policy = Policy(guesswork: guesswork)
            policy.pipeline = .singleOwner
            let directory = FileManager.default.temporaryDirectory.appending(path: "GH186-\(UUID().uuidString)")
            sim = try Simulation(directory: directory, checks: PassingChecks(), policy: policy)
            if let owner {
                // The repository adapter provides diffs for independent reviews; use the simulator to seed its repo.
                try await sim.workspace.prepare()
                let config = RepoConfig(test: .init(command: "unused"),
                                        leafTests: .init(target: "AppTests", folder: "Tests/AppTests"))
                let workspace = try RepositoryWorkspace(
                    root: sim.workspace.repoDirectory, storage: directory.appending(path: "repository"),
                    config: config, landingBranch: "main", defaultBranch: "main")
                var team = AgentTeam.scripted
                team.owner = owner
                team.reviewer = reviewer
                reconciler = Reconciler(
                    ledger: sim.ledger, tracker: LocalTrackerAdapter(tracker: sim.tracker), external: sim.external,
                    workspace: workspace, artifacts: FileArtifactStore(directory: workspace.artifactsDirectory),
                    checks: PassingChecks(), team: team, policy: policy)
            } else {
                reconciler = sim.reconciler
            }
            key = await sim.tracker.createTicket(
                title: "Greeting", description: "Welcome visitors arriving in the app.",
                acceptanceCriteria: ["Shows a greeting"], by: GH_186Tests.person).key
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: sim.directory) }
            catch { Issue.record("Cannot remove GH-186 fixture: \(error)") }
        }

        func signal(_ command: HarnessCommand) async throws {
            await sim.tracker.addLabel(command.label, to: key, by: GH_186Tests.person)
            let stopped = try await withHangGuard("GH-186 reconcile after \(command.label)") { () async -> String? in
                for _ in 0..<50 {
                    let report = await reconciler.runRound(waitForAgents: true)
                    if let reason = report.safeStop { return "Safe stop: \(reason)" }
                    if report.isIdle { return nil }
                }
                return "The harness did not idle"
            }
            try #require(stopped == nil, "After \(command.label): \(stopped ?? "")")
        }

        func comment(_ text: String) async {
            await sim.tracker.addComment(text, to: key, by: GH_186Tests.person)
        }

        func ticket() async -> Ticket? { await sim.tracker.ticket(key) }

        func posted(_ text: String) async -> Bool {
            await ticket()?.comments.contains { $0.author == .reconciler && $0.text.contains(text) } == true
        }

        func node() async throws -> NodeState {
            try #require(await sim.ledger.workingState().node(forTicket: key))
        }

        func startedRuns(for node: NodeID) async -> [StartedRun] {
            await sim.ledger.records(for: node).compactMap {
                guard case .runStarted(let id, let role) = $0.event.kind else { return nil }
                return StartedRun(id: id, role: role)
            }
        }
    }
}
