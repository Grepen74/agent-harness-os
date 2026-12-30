import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Synchronization
import Testing

extension GH_290Tests {
    enum Scenario: CaseIterable, Sendable {
        case breakdown, preview, testAuthor, implementer, owner, testReview, changeReview, diagnosis, lesson

        var pipeline: AgentPipeline { self == .owner || self == .changeReview ? .singleOwner : .relay }
        var jobKind: JobKind { self == .lesson ? .lessonWriter : .agent(role) }

        var role: AgentRole {
            switch self {
            case .breakdown, .preview: .decomposer
            case .testAuthor: .testAuthor
            case .implementer: .implementer
            case .owner: .owner
            case .testReview, .changeReview: .reviewer
            case .diagnosis, .lesson: .diagnoser
            }
        }

        func isFirstRoleOutcome(_ kind: EventKind, run: RunID) -> Bool {
            switch kind {
            case .runFinished(let finished, _): finished == run
            case .previewFinished(_, let finished, _): self == .preview && finished == run
            case .previewRecorded: self == .preview
            case .testsRecorded: self == .testAuthor
            case .changeSubmitted(let submitted, _): submitted == run
            case .questionsRaised(let asking, _): asking == role
            case .reviewRecorded(let review):
                review.run == run && ((self == .testReview && review.stage == .acceptanceTests) ||
                                      (self == .changeReview && review.stage == .change))
            case .diagnosisRecorded(let diagnosed, _): self == .diagnosis && diagnosed == run
            default: false
            }
        }
    }

    struct Issued {
        let position: Int
        let job: Job
        let claim: JobClaim
    }

    static func issued(in records: [RecordedEvent]) -> [Issued] {
        records.compactMap { record in
            guard case .jobIssued(let job, let claim) = record.event.kind else { return nil }
            return Issued(position: record.position, job: job, claim: claim)
        }
    }

    static func accepted(in records: [RecordedEvent], for issued: Issued) -> [RecordedEvent] {
        records.filter {
            guard case .jobResultAccepted(let job, let result) = $0.event.kind else { return false }
            return job.id == issued.job.id || result.jobID == issued.job.id || result.claimID == issued.claim.id
        }
    }

    static func finished(in records: [RecordedEvent], node: NodeID) -> [(run: RunID, outcome: String)] {
        records.compactMap {
            guard $0.event.node == node, case .runFinished(let run, let outcome) = $0.event.kind else { return nil }
            return (run, outcome)
        }
    }

    static func expectTelemetry(in records: [RecordedEvent], run: RunID, role: AgentRole, log: URL?) throws {
        #expect(records.contains {
            if case .runConfigurationRecorded(let configured, let fingerprint, let parts) = $0.event.kind {
                return configured == run && !fingerprint.isEmpty && parts.role == role
            }
            return false
        }, "The job's run must have its own configuration")
        #expect(records.contains {
            if case .guardHitRecorded(let guarded, let hit) = $0.event.kind {
                return guarded == run && hit == Agents.guardHit
            }
            return false
        }, "The agent's guard hit belongs to this run, not to a surrounding workflow run")
        #expect(records.contains {
            switch $0.event.kind {
            case .agentCreditsRecorded(let billed, let credits), .runCostRecorded(let billed, let credits):
                return billed == run && credits == Agents.credits
            case .runUsageRecorded(let billed, let usage):
                return billed == run && usage.costs[.aiCredits] == Agents.credits
            default: return false
            }
        }, "The agent's reported cost belongs to this run")
        let log = try #require(log)
        #expect(try String(contentsOf: log, encoding: .utf8).contains(Agents.output))
    }

    static func isAgentJob(_ job: Job) -> Bool {
        switch job.kind {
        case .agent(let role): role != .verifier
        case .lessonWriter: true
        case .check: false
        }
    }

    static func expectClaimPeak(in records: [RecordedEvent], limit: Int) {
        var open: [RunID: JobClaim] = [:]
        var peak = 0
        for record in records {
            switch record.event.kind {
            case .jobIssued(let job, let claim) where Self.isAgentJob(job):
                #expect(open.updateValue(claim, forKey: job.run) == nil)
                peak = max(peak, open.count)
            case .jobResultAccepted(let job, let result):
                if let claim = open[job.run], claim.jobID == job.id, claim.jobID == result.jobID,
                   claim.id == result.claimID {
                    open.removeValue(forKey: job.run)
                }
            case .jobClaimClosed(let jobID, let claimID):
                if let run = open.first(where: { $0.value.jobID == jobID && $0.value.id == claimID })?.key {
                    open.removeValue(forKey: run)
                }
            default: break
            }
        }
        #expect(peak == limit, "There must never be more than \(limit) simultaneous claims in the ledger prefix")
        #expect(open.isEmpty, "All jobs in the fixture should have completed")
    }

    final class RecordingStore: LedgerStore {
        private let inner = InMemoryLedgerStore()
        private let writes = Mutex([[RecordedEvent]]())

        init() {}

        convenience init(replaying batches: [[RecordedEvent]]) throws {
            self.init()
            for batch in batches { try append(batch) }
        }

        var batches: [[RecordedEvent]] { writes.withLock { $0 } }

        func append(_ records: [RecordedEvent]) throws {
            writes.withLock {
                inner.append(records)
                $0.append(records)
            }
        }

        func loadAll() throws -> [RecordedEvent] { writes.withLock { _ in inner.loadAll() } }

        func readForVerification(after checkpoint: LedgerStorageCheckpoint?) throws -> LedgerStorageRead {
            try writes.withLock { _ in try inner.readForVerification(after: checkpoint) }
        }
    }

    struct Barrier: Sendable {
        let entered = TestGate()
        let release = TestGate()
        let cancelled = TestGate()
    }

    actor Agents: Decomposer, TestAuthor, Implementer, Owner, Reviewer, Diagnoser {
        struct Entry: Sendable {
            let scenario: Scenario
            let run: RunID?
            let batches: [[RecordedEvent]]
            let log: URL?
        }

        static let output = "The fixture agent is making progress."
        static let credits = 0.25
        static let guardHit = GuardHit(rule: "fixture-write", target: "unrelated.swift", decision: .warn,
                                       reason: "The edit is outside the expected paths.")
        private let store: RecordingStore
        private var barriers: [NodeID: Barrier] = [:]
        private var previews: Set<NodeID> = []
        private(set) var calls: [Entry] = []

        init(store: RecordingStore) { self.store = store }

        func hold(_ node: NodeID, at barrier: Barrier) { barriers[node] = barrier }
        func markPreview(_ node: NodeID) { previews.insert(node) }

        func enter(_ scenario: Scenario, node: NodeID?, run: RunID? = nil, log: URL?) async throws {
            let batches = store.batches
            AgentLog.append(Self.output, to: log)
            AgentRunRecording.current?.record(guardHit: Self.guardHit)
            AgentRunRecording.current?.record(credits: Self.credits)
            calls.append(Entry(scenario: scenario, run: run, batches: batches, log: log))
            if let node, let barrier = barriers.removeValue(forKey: node) {
                barrier.entered.open()
                do {
                    try await barrier.release.wait()
                } catch is CancellationError {
                    barrier.cancelled.open()
                    // Simulate an agent that still returns an answer when the runner cancels it.
                }
            }
        }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            let scenario: Scenario = previews.contains(request.spec.id) ? .preview : .breakdown
            try await enter(scenario, node: request.spec.id, log: request.log)
            return Breakdown(children: [], report: Self.question)
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            try await enter(.testAuthor, node: task.spec.id, run: task.run, log: task.log)
            let folder = task.directory.appending(path: task.testFolder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "import Testing\n".write(to: folder.appending(path: "SmallTests.swift"), atomically: true, encoding: .utf8)
            return AgentReport()
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            try await enter(.implementer, node: task.spec.id, run: task.run, log: task.log)
            return Self.question
        }

        func own(_ task: AgentTask) async throws -> AgentReport {
            try await enter(.owner, node: task.spec.id, run: task.run, log: task.log)
            return Self.question
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            let tests = request.stage == .acceptanceTests
            try await enter(tests ? .testReview : .changeReview, node: request.spec.id, log: request.log)
            return ReviewResult(passed: tests, findings: tests ? [] : ["Return to the owner before landing."])
        }

        func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis {
            try await enter(.diagnosis, node: nil, log: request.log)
            return Diagnosis(cause: "A dependency is missing.", nextStep: "Restore it and add harness:retry.")
        }

        private static let question = AgentReport(questions: ["Which display name should this use?"])
    }

    actor ObservingRunner: AgentOSCore.Runner {
        struct Dispatch: Sendable {
            let job: Job
            let claim: JobClaim
        }

        nonisolated let id: String
        private let local: LocalRunner
        private(set) var dispatches: [Dispatch] = []

        init(id: String, workspace: any Workspace) {
            self.id = id
            local = LocalRunner(id: id, workspace: workspace)
        }

        func runAgent<Value: Sendable>(_ job: Job, claim: JobClaim, in directory: URL?, log: URL?,
                                      operation: @Sendable () async throws -> Value) async throws -> AgentJobExecution<Value> {
            dispatches.append(Dispatch(job: job, claim: claim))
            return try await local.runAgent(job, claim: claim, in: directory, log: log, operation: operation)
        }
    }

    struct Fixture: Sendable {
        static let runnerID = "on-machine"
        static let person = Participant.human("Operator")
        let store: RecordingStore
        let ledger: Ledger
        let tracker: LocalTracker
        let workspace: RecordingWorkspace
        let agents: Agents
        let runner: ObservingRunner
        let reconciler: Reconciler
        private let policy: Policy
        private let team: AgentTeam

        init(limit: Int = 1, pipeline: AgentPipeline = .relay, review: Bool = false,
             implementer: ((RecordingWorkspace) -> any Implementer)? = nil) throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "gh-290-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            store = RecordingStore()
            ledger = try Ledger(store: store)
            tracker = LocalTracker(store: nil)
            workspace = RecordingWorkspace(root: root)
            agents = Agents(store: store)
            runner = ObservingRunner(id: Self.runnerID, workspace: workspace)
            var policy = Policy(maxParallelAgents: limit)
            policy.pipeline = pipeline
            policy.review.level = review ? .agent : .none
            self.policy = policy
            var team = AgentTeam(name: "Claim fixture", decomposer: agents, testAuthor: agents,
                                 implementer: implementer?(workspace) ?? agents)
            team.owner = agents
            team.reviewer = agents
            team.diagnoser = agents
            team.runSettings = { _ in AgentRunSettings(model: "configured-model", effort: "low") }
            self.team = team
            reconciler = Self.make(ledger: ledger, tracker: tracker, workspace: workspace, team: team,
                                   policy: policy, runner: runner)
        }

        private static func make(ledger: Ledger, tracker: LocalTracker, workspace: RecordingWorkspace, team: AgentTeam,
                                 policy: Policy, runner: ObservingRunner) -> Reconciler {
            Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: NoDependencies(),
                       workspace: workspace, artifacts: FileArtifactStore(directory: workspace.root.appending(path: "logs")),
                       checks: PassingChecks(), team: team, policy: policy, runner: runner)
        }

        func makeReconciler(ledger: Ledger) -> Reconciler {
            Self.make(ledger: ledger, tracker: tracker, workspace: workspace, team: team, policy: policy,
                      runner: ObservingRunner(id: Self.runnerID, workspace: workspace))
        }

        func round(waiting: Bool = false) async throws {
            let report = try await withHangGuard("run a reconciliation round") {
                if waiting { await reconciler.runRound(waitForAgents: true) } else { await reconciler.runRound() }
            }
            try #require(report.safeStop == nil, "Unexpected safe stop: \(report.safeStop ?? "")")
        }

        func drain(_ node: NodeID) async throws {
            try await withHangGuard("drain only \(node)'s agent") { await reconciler.waitForAgents(for: [node]) }
        }

        func advanceUntilFinished(_ nodes: Set<NodeID>) async throws {
            try await eventually("the expected runs to finish for \(nodes.sorted())") {
                try await round()
                let records = try store.loadAll()
                return nodes.allSatisfy { !GH_290Tests.finished(in: records, node: $0).isEmpty }
            }
        }

        func seed(_ title: String, kind: NodeKind = .leaf, phase: Phase = .specified, gate: Gate? = nil) async throws -> NodeSpec {
            let ticket = await ticket(title)
            let node = "wn-\(ticket.key)"
            let spec = NodeSpec(id: node, parent: nil, kind: kind, title: title, intent: "Exercise \(title).",
                                acceptanceCriteria: ticket.acceptanceCriteria, touches: [title],
                                predictedPaths: ["Sources/\(node).swift"])
            try await write(node, .nodeCreated(spec: spec, ticket: ticket.key))
            if phase != .specified {
                let directory = try await workspace.createWorktree(for: node)
                let tests = directory.appending(path: workspace.testFolder(for: spec))
                try await write(node, .testsFixed(digest: Hashing.digest(of: tests)), .phaseChanged(to: phase))
            }
            if let gate {
                try await ledger.append([LedgerEvent(node: node, by: Self.person, kind: .gateOpened(gate))])
            }
            return spec
        }

        func readyLeaves(_ count: Int) async throws -> [NodeSpec] {
            var leaves: [NodeSpec] = []
            for serial in 1...count {
                leaves.append(try await seed("Ready \(serial)", phase: .ready, gate: .build))
            }
            return leaves
        }

        func ticket(_ title: String) async -> Ticket {
            await tracker.createTicket(title: title, description: "Demonstrate \(title).",
                                       acceptanceCriteria: ["Display the result."], by: Self.person)
        }

        func ticketKey(for spec: NodeSpec) -> String { String(spec.id.dropFirst("wn-".count)) }

        func label(_ label: String, ticket: String) async { await tracker.addLabel(label, to: ticket, by: Self.person) }

        func write(_ node: NodeID, _ events: EventKind...) async throws {
            try await ledger.append(events.map { LedgerEvent(node: node, by: .reconciler, kind: $0) })
        }

        func remove() {
            do { try FixtureFolder.remove(workspace.root) }
            catch { Issue.record("Could not remove the fixture: \(error)") }
        }
    }

    private struct NoDependencies: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    private struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "One test passed.", log: "One test passed.")
        }
    }
}
