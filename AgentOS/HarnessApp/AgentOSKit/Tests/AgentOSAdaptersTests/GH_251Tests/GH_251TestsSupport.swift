import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_251Tests {
    enum Check: Sendable {
        case success
        case failure([String])

        var output: CheckOutput {
            switch self {
            case .success:
                CheckOutput(passed: true, summary: "Checks passed", log: "Test run with 1 test passed.")
            case .failure(let suites):
                CheckOutput(
                    passed: false, summary: "Checks failed",
                    log: suites.map { "Test Case '-[\($0) preservesBehavior]' failed" }.joined(separator: "\n"),
                    failingTargets: ["InferredTarget"],
                    failureLocations: suites.map { CheckFailureLocation(suite: $0) }
                )
            }
        }
    }

    enum Fixture {
        struct Leaf: Sendable {
            let ticket: String
            let priorAttempts: Int
            var id: NodeID { "wn-\(ticket)" }
            var suite: String { spec.testTarget }
            var candidate: String { "\(ticket)-rebased-tip" }
            var spec: NodeSpec {
                NodeSpec(id: id, parent: Fixture.parent.id, kind: .leaf, title: ticket,
                         intent: "Land finished work", acceptanceCriteria: ["Preserves existing behavior"])
            }
        }

        struct Diagnosis {
            let node: NodeID?
            let suites: [String]
            let landing: String
        }

        struct Result {
            let state: WorkingState
            let records: [RecordedEvent]
            let comments: [NodeID: [String]]

            var diagnoses: [Diagnosis] {
                records.compactMap { record in
                    guard case .unreliableTestDiagnosed(let suites, let landing) = record.event.kind else { return nil }
                    return Diagnosis(node: record.event.node, suites: suites, landing: landing)
                }
            }

            func diagnosis(for node: NodeID) -> Diagnosis? {
                let matches = diagnoses.filter { $0.node == node }
                #expect(matches.count <= 1, "Do not duplicate the diagnosis for \(node)")
                return matches.first
            }
        }

        private static let parent = NodeSpec(id: "wn-DEMO", parent: nil, kind: .composite, title: "Demo requirement",
                                             intent: "Land finished leaves", acceptanceCriteria: ["Ship the leaves"])

        static func run(leaves: [Leaf], full: [Check], baseline: Check = .success,
                        waitsToLand: Bool = false) async throws -> Result {
            let root = try makeDirectory()
            defer { removeDirectory(root) }
            let store = FileLedgerStore(fileURL: root.appending(path: "ledger.jsonl"))
            let ledger = try Ledger(store: store)
            let workspace = LandingWorkspace(root: root, leaves: leaves, waitsToLand: waitsToLand)
            let tracker = LandingTracker()
            let agents = UnusedAgents()
            var policy = Policy(maxAttempts: 5)
            policy.landingBatchSize = leaves.count
            policy.infrastructureRetryDelays = []
            let reconciler = Reconciler(
                ledger: ledger, tracker: tracker, external: NoExternalSystem(), workspace: workspace,
                artifacts: FileArtifactStore(directory: root.appending(path: "evidence")),
                checks: ScriptedChecks(full: full, baseline: baseline, snapshot: workspace.snapshot),
                team: AgentTeam(name: "Landing fixture", decomposer: agents, testAuthor: agents, implementer: agents),
                policy: policy
            )

            try await ledger.append([
                LedgerEvent(node: parent.id, by: .human("Developer"), kind: .nodeCreated(spec: parent, ticket: "DEMO")),
                LedgerEvent(node: parent.id, by: .reconciler, kind: .phaseChanged(to: .split)),
            ])
            for leaf in leaves {
                let testFolder = workspace.testFolder(for: leaf.spec)
                let worktreeTests = workspace.worktree(for: leaf.id).appending(path: testFolder)
                for folder in [worktreeTests, workspace.batchDirectory.appending(path: testFolder)] {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data("// fixed fixture".utf8).write(to: folder.appending(path: "\(leaf.suite).swift"))
                }
                let kinds: [EventKind] = [
                    .testsFixed(digest: Hashing.digest(of: worktreeTests)),
                    .changeSubmitted(run: "build-\(leaf.id)", commit: "\(leaf.ticket)-submitted-tip"),
                    .phaseChanged(to: .landing),
                ] + (0..<leaf.priorAttempts).map { .attemptFailed(summary: "Prior implementation failure \($0)") }
                try await ledger.append([
                    LedgerEvent(node: leaf.id, by: .human("Developer"), kind: .nodeCreated(spec: leaf.spec, ticket: leaf.ticket)),
                    LedgerEvent(node: leaf.id, by: .human("Developer"), kind: .gateOpened(.build)),
                ] + kinds.map { LedgerEvent(node: leaf.id, by: .reconciler, kind: $0) })
            }

            let round = try await withHangGuard("finishing the landing round") {
                await reconciler.runRound(waitForAgents: true)
            }
            try #require(round.safeStop == nil, "The landing round stopped: \(round.safeStop ?? "")")
            let reopened = try Ledger(store: store)
            try #require(await reopened.verifyChain().isIntact)
            var comments: [NodeID: [String]] = [:]
            for leaf in leaves { comments[leaf.id] = await tracker.comments(on: leaf.ticket) }
            return await Result(state: reopened.workingState(), records: reopened.allRecords(), comments: comments)
        }

        static func makeDirectory() throws -> URL {
            let root = FileManager.default.temporaryDirectory.appending(path: "GH-251-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            return root
        }

        static func removeDirectory(_ root: URL) {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not clean up the landing fixture: \(error)") }
        }
    }

    private actor ScriptedChecks: CheckRunner {
        var full: [Check]
        let baseline: Check
        let snapshot: URL

        init(full: [Check], baseline: Check, snapshot: URL) {
            self.full = full
            self.baseline = baseline
            self.snapshot = snapshot
        }

        func runChecks(in directory: URL, only suite: String?) -> CheckOutput {
            if suite != nil { return Check.success.output }
            if directory == snapshot { return baseline.output }
            guard !full.isEmpty else {
                Issue.record("Unexpected full check in \(directory.lastPathComponent)")
                return CheckOutput(passed: false, summary: "Unscripted full check", log: "")
            }
            return full.removeFirst().output
        }
    }

    private struct LandingWorkspace: Workspace {
        let root: URL
        let leaves: [Fixture.Leaf]
        let waitsToLand: Bool
        var snapshot: URL { root.appending(path: "baseline") }
        var batchDirectory: URL { root.appending(path: "batch") }
        var supportsLandingBatches: Bool { true }
        var testArea: String { "Tests/" }
        var agentContext: String { "" }

        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "work/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL { worktree(for: id) }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            throw AgentFailure("Landing must not commit implementation changes")
        }
        func head(of directory: URL) async throws -> String {
            if directory == snapshot { return "baseline-tip" }
            return try candidate(for: directory.lastPathComponent)
        }
        func changedFiles(in directory: URL) async throws -> [String] {
            ["Sources/\(directory.lastPathComponent).swift"]
        }
        func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { try candidate(for: id) }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
        func createSnapshot() async throws -> URL? { snapshot }
        func requirementIsMerged(_ requirement: NodeIdentity) async throws -> Bool { true }

        func createLandingBatch(for nodes: [NodeID]) async throws -> LandingBatchWorkspace {
            let members = try nodes.map {
                try LandingBatchMember(node: $0, commit: candidate(for: $0), changedFiles: ["Sources/\($0).swift"])
            }
            guard let last = members.last else { throw AgentFailure("Cannot form an empty landing batch") }
            return LandingBatchWorkspace(directory: batchDirectory, branch: "agentos/DEMO", baseCommit: "baseline-tip",
                                         candidateCommit: last.commit, members: members)
        }
        func landBatch(_ batch: LandingBatchWorkspace) async throws -> LandingBatchMove {
            waitsToLand ? .waiting("The landing branch is checked out in another working copy") : .landed
        }

        private func candidate(for id: NodeID) throws -> String {
            guard let leaf = leaves.first(where: { $0.id == id }) else {
                throw AgentFailure("Unexpected landing candidate \(id)")
            }
            return leaf.candidate
        }
    }

    private actor LandingTracker: TrackerAdapter {
        var posted: [String: [String]] = [:]
        func pendingSignals() -> [Signal] { [] }
        func ticket(_ key: String) -> Ticket? {
            Ticket(key: key, title: key, description: key, acceptanceCriteria: ["Preserve behavior"],
                   createdBy: .human("Developer"))
        }
        func consume(_ signal: Signal, reply: String) {}
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) throws -> String {
            throw AgentFailure("This fixture starts with existing tickets")
        }
        func comment(on key: String, _ text: String) { posted[key, default: []].append(text) }
        func setStatus(of key: String, to status: String) {}
        func comments(on key: String) -> [String] { posted[key, default: []] }
    }

    private struct UnusedAgents: Decomposer, TestAuthor, AgentOSCore.Implementer {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("This fixture starts with an existing breakdown")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("This fixture starts with fixed acceptance tests")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("This fixture starts with submitted candidates")
        }
    }
}
