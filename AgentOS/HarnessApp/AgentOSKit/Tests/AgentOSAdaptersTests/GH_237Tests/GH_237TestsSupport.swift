import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_237Tests {
    struct Fixture: Sendable {
        let ledger: Ledger
        private let tracker = LocalTracker(project: "GH237", store: nil)
        private let reconciler: Reconciler
        private let root: URL
        private let person = Participant.human("Fixture operator")

        init(policy: Policy) throws {
            ledger = try Ledger()
            let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            root = package.appending(path: ".build/GH237-fixtures/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let agents = Agents()
            var team = AgentTeam(name: "GH-237", decomposer: agents, testAuthor: agents, implementer: agents)
            team.owner = agents
            team.reviewer = agents
            team.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "high") }
            reconciler = Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: NoExternalSystem(),
                workspace: Checkout(root: root), artifacts: FileArtifactStore(directory: root.appending(path: "artifacts")),
                checks: agents, team: team, policy: policy)
        }

        func addRequirement() async throws -> NodeID {
            let ticket = await tracker.createTicket(title: "Sample counters", description: "Count samples",
                                                     acceptanceCriteria: ["Count each kind of sample"], by: person)
            let id = "wn-\(ticket.key)"
            let spec = NodeSpec(id: id, parent: nil, kind: .composite, title: ticket.title, intent: ticket.description,
                                acceptanceCriteria: ticket.acceptanceCriteria)
            try await ledger.append([
                LedgerEvent(node: id, by: person, kind: .nodeCreated(spec: spec, ticket: ticket.key)),
                LedgerEvent(node: id, by: person, kind: .phaseChanged(to: .split)),
            ])
            return id
        }

        func addLeaf(parent: NodeID, tier: LeafTier?, build: Bool) async throws -> NodeID {
            let ticket = await tracker.createTicket(title: "Count samples", description: "Return the number of samples",
                                                     acceptanceCriteria: ["Return one for one sample"], by: person)
            let id = "wn-\(ticket.key)"
            let spec = NodeSpec(id: id, parent: parent, kind: .leaf, title: ticket.title, intent: ticket.description,
                                acceptanceCriteria: ticket.acceptanceCriteria, touches: [ticket.key],
                                predictedPaths: ["Sources/\(id).swift"])
            var events: [EventKind] = [.nodeCreated(spec: spec, ticket: ticket.key), .gateOpened(.breakdown)]
            if let tier {
                events.append(.leafTierRecorded(tier: tier, signals: .init(filesTouched: tier, newContract: .low,
                                                                          designAmbiguity: .low), source: .estimate))
            }
            if build { events.append(.gateOpened(.build)) }
            try await ledger.append(events.map { LedgerEvent(node: id, by: person, kind: $0) })
            return id
        }

        func openBuild(for node: NodeID) async throws {
            try await ledger.append([LedgerEvent(node: node, by: person, kind: .gateOpened(.build))])
        }

        func advanceUntilIdle() async throws {
            try await withHangGuard("GH-237 leaf workflows settle") {
                while !Task.isCancelled {
                    let report = await reconciler.runRound(waitForAgents: true)
                    try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                    if report.isIdle { return }
                }
                throw CancellationError()
            }
        }

        func flow(for node: NodeID) async -> Flow {
            let state = await ledger.workingState()
            var flow = Flow(status: state.nodes[node].map(state.status(of:)) ?? "missing node")
            for record in await ledger.records(for: node) {
                switch record.event.kind {
                case .runStarted(let run, let role):
                    flow.runs[run] = role
                    if role == .owner || role == .testAuthor || role == .implementer { flow.writers.append(role) }
                case .reviewRecorded(let review):
                    if review.result.passed { flow.passedReviews.insert(review.stage) }
                    if let run = review.run {
                        flow.runs[run] = .reviewer
                    } else {
                        flow.reviewsWithoutRunID += 1
                    }
                case .evidenceRecorded(let evidence) where evidence.check == "own acceptance tests on branch":
                    flow.ownSuitePassed = evidence.passed
                case .landed:
                    flow.landed = true
                default: break
                }
            }
            return flow
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove GH-237 fixture: \(error)") }
        }

        struct Flow {
            var status: String
            var writers: [AgentRole] = []
            var runs: [RunID: AgentRole] = [:]
            var passedReviews: Set<ReviewStage> = []
            var reviewsWithoutRunID = 0
            var ownSuitePassed = false
            var landed = false
        }

        private struct Agents: Decomposer, TestAuthor, Implementer, Owner, Reviewer, CheckRunner {
            func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { Breakdown(children: []) }

            func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
                try Self.write("import Testing\n@Test func countsOneSample() { #expect(sampleCount() == 1) }\n",
                               to: "\(task.testFolder)/Acceptance.swift", in: task.directory)
                return AgentReport()
            }

            func implement(_ task: AgentTask) async throws -> AgentReport {
                try Self.write("func sampleCount() -> Int { 1 }\n",
                               to: Checkout.source(in: task.directory), in: task.directory)
                return AgentReport()
            }

            func own(_ task: AgentTask) async throws -> AgentReport {
                _ = try await writeAcceptanceTests(task)
                return try await implement(task)
            }

            func review(_ request: ReviewRequest) async throws -> ReviewResult {
                let findings = request.acceptanceTests.isEmpty ? ["Missing acceptance tests."] : []
                return ReviewResult(passed: findings.isEmpty, findings: findings)
            }

            func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
                let paths = Checkout.paths(in: directory)
                let passed = paths.allSatisfy {
                    FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
                }
                return passed ? CheckOutput(passed: true, summary: "Passed", log: "Test run with 1 test passed")
                    : CheckOutput(passed: false, summary: "Missing candidate files", log: paths.joined(separator: "\n"))
            }

            private static func write(_ text: String, to path: String, in directory: URL) throws {
                let file = directory.appending(path: path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
        }

        private struct Checkout: Workspace {
            let root: URL
            let testArea = "Tests/"
            let agentContext = ""

            static func source(in directory: URL) -> String { "Sources/\(directory.lastPathComponent).swift" }
            static func paths(in directory: URL) -> [String] {
                ["Tests/\(directory.lastPathComponent)/Acceptance.swift", source(in: directory)]
            }

            func prepare() async throws {}
            func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
            func worktree(for id: NodeID) -> URL { root.appending(path: id) }
            func createWorktree(for id: NodeID) async throws -> URL {
                let directory = worktree(for: id)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                return directory
            }
            func removeWorktree(for id: NodeID) async throws {
                try FileManager.default.removeItem(at: worktree(for: id))
            }
            func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
                try await head(of: directory)
            }
            func head(of directory: URL) async throws -> String { "candidate-\(directory.lastPathComponent)" }
            func changedFiles(in directory: URL) async throws -> [String] {
                Self.paths(in: directory).filter {
                    FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
                }
            }
            func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
                let files = try await changedFiles(in: directory)
                return try await ReviewContext(baseBranch: branch, commit: head(of: directory),
                                               fullDiff: files.joined(separator: "\n"), changedFiles: files,
                                               recentChanges: [], uiEvidence: nil)
            }
            func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.id)" }
            func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
            func abortRebase(_ directory: URL) async throws {}
            func resetForRework(_ directory: URL) async throws {}
            func landOnMain(_ id: NodeID) async throws -> String { "landed-\(id)" }
            func existingComponents() -> [String] { [] }
            func prepareBuild(in directory: URL) async throws {}
        }
    }
}
