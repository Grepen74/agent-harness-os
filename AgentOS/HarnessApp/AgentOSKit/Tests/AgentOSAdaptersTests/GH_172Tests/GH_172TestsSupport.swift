import AgentOSCore
import AgentOSTestSupport
import Foundation
import Synchronization
import Testing

extension GH_172Tests {
    enum BudgetCase: CaseIterable, Sendable {
        case below, reached, exceeded, zero, unlimited
        var budget: Double? { self == .unlimited ? nil : self == .zero ? 0 : 5 }
        var credits: Double {
            switch self {
            case .below: 4.5
            case .reached: 5
            case .exceeded, .unlimited: 20
            case .zero: 0
            }
        }
        var shouldStart: Bool { self == .below || self == .unlimited }
    }

    static func withFixture(_ body: @Sendable (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        let result: Result<Void, any Error>
        do { try await body(fixture); result = .success(()) }
        catch { result = .failure(error) }
        for runner in fixture.runners.withLock({ $0 }) {
            await runner.shutdown(reason: "GH-172 fixture cleanup")
        }
        try FileManager.default.removeItem(at: fixture.root)
        try result.get()
    }

    static func spec(_ id: String, kind: NodeKind = .leaf) -> NodeSpec {
        NodeSpec(id: id, parent: nil, kind: kind, title: id, intent: "Exercise benchmark gates and credit limits",
                 acceptanceCriteria: ["Observe the benchmark outcome"], touches: [id])
    }

    static func expectBenchmarkAuthor(_ participant: Participant) {
        #expect(participant == .benchmark(onBehalfOf: "Morgan"))
        #expect(participant.label == "benchmark (on behalf of Morgan)")
        #expect(participant != .human("Morgan"))
        #expect(!participant.isHuman, "Benchmark approval must not make it a human for unrelated permissions.")
    }

    static func expectAccepted(_ command: HarnessCommand, ticket: String, in records: [RecordedEvent]) throws {
        let accepted = records.filter {
            if case .signalAccepted(let key, let requested, _) = $0.event.kind {
                return key == ticket && requested == command
            }
            return false
        }
        #expect(accepted.count == 1)
        for record in accepted { Self.expectBenchmarkAuthor(record.event.by) }
    }

    static func replay(_ ledger: Ledger) async throws -> Ledger {
        let store = InMemoryLedgerStore()
        store.append(try Hashing.decoder().decode(
            [RecordedEvent].self, from: Hashing.canonicalJSON(await ledger.allRecords())))
        return try Ledger(store: store)
    }

    final class Fixture: Sendable {
        let root: URL
        let ledger: Ledger
        let tracker = Tracker()
        let agents = Agents()
        let runners = Mutex<[Reconciler]>([])
        var workspace: MemoryWorkspace { MemoryWorkspace(root: root) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "GH172-\(UUID())")
            ledger = try Ledger()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func reconciler(benchmarkPerson: String? = nil, aiCreditBudget: Double? = nil,
                        parallel: Int = 2, diagnoser: Bool = false) -> Reconciler {
            var team = AgentTeam(name: "GH-172", decomposer: agents, testAuthor: agents, implementer: agents)
            if diagnoser { team.diagnoser = agents }
            let runner = Reconciler(
                ledger: ledger, tracker: tracker, external: NoExternal(), workspace: workspace,
                artifacts: Artifacts(), checks: Checks(), team: team,
                policy: Policy(maxParallelAgents: parallel),
                benchmarkPerson: benchmarkPerson, aiCreditBudget: aiCreditBudget)
            runners.withLock { $0.append(runner) }
            return runner
        }

        func seed(_ spec: NodeSpec, kinds: [EventKind] = []) async throws {
            await tracker.add(spec)
            try await ledger.append(([.nodeCreated(spec: spec, ticket: spec.id)] + kinds).map {
                LedgerEvent(node: spec.id, by: .reconciler, kind: $0)
            })
        }

        func seedGateNode(for command: HarnessCommand, suffix: String = "") async throws -> NodeSpec {
            let spec = GH_172Tests.spec("gate-\(command.rawValue)\(suffix)", kind: command == .build ? .leaf : .composite)
            try await seed(spec, kinds: [
                .phaseChanged(to: command == .build ? .ready : .specified),
                .flagSet(.escalated, reason: "Hold agent work while inspecting the gate"),
            ])
            return spec
        }

        func seedRole(_ role: AgentRole, suffix: String = "") async throws -> NodeSpec {
            let spec = GH_172Tests.spec("role-\(role.rawValue)\(suffix)", kind: role == .decomposer ? .composite : .leaf)
            let directory = try await workspace.createWorktree(for: spec.id)
            let tests = directory.appending(path: workspace.testFolder(for: spec))
            try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
            try "// Acceptance fixture\n".write(to: tests.appending(path: "Acceptance.swift"),
                                                atomically: true, encoding: .utf8)
            var kinds: [EventKind] = []
            if role == .implementer {
                kinds += [.testsFixed(digest: Hashing.digest(of: tests)), .phaseChanged(to: .ready)]
            }
            if role == .diagnoser { kinds += [.flagSet(.escalated, reason: "Inspect this stopped work")] }
            try await seed(spec, kinds: kinds)
            try await ledger.append([LedgerEvent(node: spec.id, by: .human("Morgan"),
                kind: .gateOpened(role == .implementer ? .build : .breakdown))])
            return spec
        }

        func seedHistoricalCredits(_ credits: Double) async throws {
            for (index, value) in [credits / 2, credits / 2].enumerated() {
                let spec = GH_172Tests.spec("past-\(index)")
                try await seed(spec, kinds: [
                    .runStarted(run: "past-run-\(index)", role: .implementer),
                    .runFinished(run: "past-run-\(index)", outcome: "finished"),
                    .agentCreditsRecorded(run: "past-run-\(index)", credits: value),
                    .phaseChanged(to: .proven),
                ])
            }
        }

        func round(_ runner: Reconciler, waiting: Bool = true) async throws {
            let report = try await withHangGuard("GH-172 reconciler round") {
                await runner.runRound(waitForAgents: waiting)
            }
            try #require(report.safeStop == nil, "Unexpected fixture safe stop: \(report.safeStop ?? "")")
        }

        func totalCredits() async -> Double {
            await ledger.workingState().nodes.values.reduce(0) { $0 + $1.recordedAICredits }
        }
    }

    final class Control: Sendable {
        let credits: [Double]
        let entered = TestGate()
        let release = TestGate()
        init(credits: [Double]) { self.credits = credits }
    }

    actor Agents: Decomposer, TestAuthor, Implementer, Diagnoser {
        private(set) var calls: [NodeID] = []
        private var controls: [NodeID: Control] = [:]
        func hold(_ node: NodeID, at control: Control) { controls[node] = control }

        private func execute(_ id: NodeID) async throws {
            calls.append(id)
            let recording = try #require(AgentRunRecording.current, "The existing usage reporting context must work.")
            if let control = controls[id] {
                for credit in control.credits { recording.record(credits: credit) }
                control.entered.open()
                try await control.release.wait()
            }
            throw AgentFailure("GH-172 fixture run finished with a reported failure")
        }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            try await execute(request.spec.id)
            return Breakdown(children: [])
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            try await execute(task.spec.id)
            return AgentReport()
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            try await execute(task.spec.id)
            return AgentReport()
        }
        func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis {
            try await execute(request.ticketKey)
            return Diagnosis(cause: "Fixture", nextStep: "Review the stopped work")
        }
    }

    actor Tracker: TrackerAdapter {
        private var tickets: [String: Ticket] = [:]
        private var signals: [Signal] = []
        private(set) var replies: [String] = []
        func add(_ spec: NodeSpec) {
            tickets[spec.id] = Ticket(key: spec.id, title: spec.title, description: spec.intent,
                                     acceptanceCriteria: spec.acceptanceCriteria, createdBy: .human("Morgan"))
        }
        func addAnswer(_ text: String, to key: String) {
            tickets[key]?.comments.append(Comment(author: .human("Morgan"), text: text))
        }
        func send(_ command: HarnessCommand, to key: String, by participant: Participant) {
            signals.append(Signal(ticket: key, command: command, setBy: participant))
        }
        func pendingSignals() async -> [Signal] { signals }
        func ticket(_ key: String) async -> Ticket? { tickets[key] }
        func consume(_ signal: Signal, reply: String) async {
            signals.removeAll { $0.ticket == signal.ticket && $0.command == signal.command }
            replies.append(reply)
        }
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) async throws -> String {
            throw AgentFailure("GH-172 fixture does not create children")
        }
        func comment(on key: String, _ text: String) async {
            tickets[key]?.comments.append(Comment(author: .reconciler, text: text))
        }
        func setStatus(of key: String, to status: String) async { tickets[key]?.status = status }
    }

    struct MemoryWorkspace: Workspace {
        let root: URL
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "candidate" }
        func head(of directory: URL) async throws -> String { "candidate" }
        func changedFiles(in directory: URL) async throws -> [String] { ["Engine/\(directory.lastPathComponent).swift"] }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.id)" }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { "landed-\(id)" }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
    }

    struct NoExternal: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }
    struct Artifacts: ArtifactStore {
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            StoredArtifact(path: name, sha256: Hashing.sha256(contents))
        }
    }
    struct Checks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture passed", log: "")
        }
    }
}
