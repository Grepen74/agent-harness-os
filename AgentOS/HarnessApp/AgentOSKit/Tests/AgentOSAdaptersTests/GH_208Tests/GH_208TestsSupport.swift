import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_208Tests {
    struct Fixture: Sendable {
        static let build = HarnessBuild(commit: nil, modified: false)
        private static let login = "Taylor"
        private let directory: URL
        private let operatorAccount: Participant
        let ledger: Ledger
        let tracker = LocalTracker(project: "WORK", store: nil)
        let runner: Reconciler

        init(budget: RunBudget? = nil) throws {
            ledger = try Ledger()
            directory = FileManager.default.temporaryDirectory.appending(path: "GH208-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let usd = USDRuntime()
            let team = AgentTeam(name: "Mixed runtime", decomposer: usd, testAuthor: usd, implementer: CopilotRuntime())
            var policy = AgentOSCore.Policy(maxParallelAgents: 1)
            policy.review.level = .none
            let benchmarkPerson = budget.map { _ in Self.login }
            operatorAccount = benchmarkPerson.map { .benchmark(onBehalfOf: $0) } ?? .human(Self.login)
            runner = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                                external: GH_172Tests.NoExternal(), workspace: LocalWorkspace(root: directory),
                                artifacts: GH_172Tests.Artifacts(), checks: GH_172Tests.Checks(), team: team,
                                policy: policy, benchmarkPerson: benchmarkPerson, budget: budget)
        }

        func recordBenchmarkStart(_ budget: RunBudget) async throws {
            let session = BenchmarkSessionContext(startedBy: Self.login, budget: budget,
                                                  pipelineVariant: "relay", harnessBuild: Self.build)
            try await ledger.append([
                LedgerEvent(node: nil, by: .human(Self.login), kind: .benchmarkSessionStarted(session))
            ])
        }

        func start() async -> String {
            let ticket = await tracker.createTicket(title: "Provide a greeting and farewell",
                                                    description: "Expose both messages from the engine.",
                                                    acceptanceCriteria: ["People see a greeting and a farewell."],
                                                    by: .human(Self.login))
            await signal(.breakdown, on: ticket.key)
            return ticket.key
        }

        func signal(_ command: HarnessCommand, on ticket: String) async {
            await tracker.addLabel(command.label, to: ticket, by: operatorAccount)
        }

        func drain() async throws {
            try await withHangGuard("Mixed-runtime work reaches idle") {
                while true {
                    try Task.checkCancellation()
                    let round = await runner.runRound(waitForAgents: true)
                    try #require(round.safeStop == nil, "Unexpected safe stop: \(round.safeStop ?? "")")
                    if round.isIdle { return }
                }
            }
        }

        func cleanUp() {
            do { try FixtureFolder.remove(directory) }
            catch { Issue.record("Could not remove mixed-runtime fixture: \(error)") }
        }
    }
}

private struct USDRuntime: Decomposer, TestAuthor {
    func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
        let recorder = try #require(AgentRunRecording.current)
        recorder.record(usage: RunUsage(costs: [.usd: 0.42], inputTokens: 1200, outputTokens: 300))
        return Breakdown(children: [
            ChildProposal(title: "Show a greeting", acceptanceCriteria: ["The greeting says Hello."]),
            ChildProposal(title: "Show a farewell", acceptanceCriteria: ["The farewell says Goodbye."]),
        ])
    }

    func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
        let recorder = try #require(AgentRunRecording.current)
        recorder.record(usage: RunUsage(costs: [.usd: 0.42], inputTokens: 800, outputTokens: 200))
        try write("""
            import Testing
            @Suite struct \(task.spec.testTarget) {
                @Test func displaysTheMessage() {}
            }
            """, under: task.directory, at: "\(task.testFolder)/Acceptance.swift")
        return AgentReport()
    }
}

private struct CopilotRuntime: AgentOSCore.Implementer {
    func implement(_ task: AgentTask) async throws -> AgentReport {
        let recorder = try #require(AgentRunRecording.current)
        recorder.record(usage: RunUsage(costs: [.aiCredits: 0.25]))
        try write("// \(task.spec.title)\n", under: task.directory, at: "Engine/\(task.spec.id).swift")
        return AgentReport()
    }
}

private struct LocalWorkspace: Workspace {
    let root: URL
    let testArea = "Tests/"
    let agentContext = ""

    func prepare() async throws {}
    func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
    func worktree(for id: NodeID) -> URL { root.appending(path: id) }
    func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
    func existingComponents() -> [String] { [] }

    func createWorktree(for id: NodeID) async throws -> URL {
        let directory = worktree(for: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func removeWorktree(for id: NodeID) async throws { try FixtureFolder.remove(worktree(for: id)) }
    func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "commit-\(author)" }
    func head(of directory: URL) async throws -> String { "head-\(directory.lastPathComponent)" }
    func changedFiles(in directory: URL) async throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }
    }
    func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
    func abortRebase(_ directory: URL) async throws {}
    func resetForRework(_ directory: URL) async throws {}
    func landOnMain(_ id: NodeID) async throws -> String { "landed-\(id)" }
    func requirementIsMerged(_ requirement: NodeIdentity) async throws -> Bool { true }
    func prepareBuild(in directory: URL) async throws {}
}

private func write(_ text: String, under directory: URL, at path: String) throws {
    let file = directory.appending(path: path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: file, atomically: true, encoding: .utf8)
}
