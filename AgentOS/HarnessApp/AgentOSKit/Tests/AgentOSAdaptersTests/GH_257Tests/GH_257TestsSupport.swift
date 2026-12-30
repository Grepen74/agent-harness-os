import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import CryptoKit
import Foundation
import Synchronization
import Testing

extension GH_257Tests {
    struct Tightening: Hashable {
        let node: NodeID?
        let setting: String
        let pinned: String?
        let applied: String

        init(_ node: NodeID?, _ setting: String, _ pinned: String?, _ applied: String) {
            self.node = node
            self.setting = setting
            self.pinned = pinned
            self.applied = applied
        }
    }

    actor ImplementerProbe: Implementer {
        let report: AgentReport
        private(set) var tasks: [AgentTask] = []

        init(report: AgentReport = AgentReport()) { self.report = report }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            tasks.append(task)
            return report
        }
    }

    actor ReviewProbe: Reviewer {
        let passes: Bool
        private(set) var requests: [ReviewRequest] = []

        init(passes: Bool = true) { self.passes = passes }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            requests.append(request)
            return ReviewResult(passed: passes, findings: passes ? [] : ["Add regression coverage."])
        }
    }

    final class Fixture: Sendable {
        private static let person = Participant.human("Alex")
        private let directory: URL
        private let workspace: Checkout
        private let store: InMemoryLedgerStore
        private let activeLedger: Mutex<Ledger>
        private var ledger: Ledger { activeLedger.withLock { $0 } }
        let tracker = LocalTracker(project: "GH", store: nil)

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH257-\(UUID())")
            workspace = Checkout(root: directory)
            let store = InMemoryLedgerStore()
            self.store = store
            activeLedger = Mutex(try Ledger(store: store))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove GH-257 fixture: \(error)") }
        }

        func reconciler(_ policy: AgentOSCore.Policy, implementer: ImplementerProbe = ImplementerProbe(),
                        reviewer: ReviewProbe = ReviewProbe(), modelSuffix: String = "original",
                        reopeningLedger: Bool = false) throws -> Reconciler {
            if reopeningLedger {
                let replayed = try Ledger(store: store)
                activeLedger.withLock { $0 = replayed }
            }
            var team = AgentTeam(name: "Workflow probes", decomposer: UnusedPlanner(), testAuthor: UnusedPlanner(),
                                 implementer: implementer)
            team.owner = OwnerProbe()
            team.reviewer = reviewer
            team.runSettings = { role in
                guard role != .verifier else { return nil }
                let model = role == .reviewer ? policy.review.reviewer.model : "\(role.rawValue)-\(modelSuffix)"
                return model.map { AgentRunSettings(model: $0, effort: modelSuffix == "original" ? "low" : "high") }
            }
            return Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: NoExternalSystem(),
                workspace: workspace, artifacts: FileArtifactStore(directory: directory.appending(path: "artifacts")),
                checks: PassingChecks(), team: team, policy: policy)
        }

        func requirement(started: Bool = true) async throws -> NodeID {
            let ticket = await tracker.createTicket(
                title: "Account services", description: "Serve account holders.",
                acceptanceCriteria: ["Respond to requests"], by: Self.person)
            let spec = NodeSpec(id: "wn-\(ticket.key)", kind: .composite, title: ticket.title,
                                intent: "Serve account holders", acceptanceCriteria: ticket.acceptanceCriteria)
            var events = [LedgerEvent(node: spec.id, by: Self.person, kind: .nodeCreated(spec: spec, ticket: ticket.key))]
            if started {
                events += [
                    LedgerEvent(node: spec.id, by: Self.person, kind: .gateOpened(.breakdown)),
                    LedgerEvent(node: spec.id, by: .reconciler, kind: .phaseChanged(to: .split)),
                ]
            }
            try await ledger.append(events)
            return spec.id
        }

        // Seed a leaf with tests already fixed and no build approval, so it stays put during the pinning round.
        func leaf(under parent: NodeID, area: String = "Accounts") async throws -> NodeID {
            let parentTicket = try await node(parent).ticket
            let ticket = await tracker.createTicket(
                title: "Handle \(area) requests", description: "Handle valid requests.",
                acceptanceCriteria: ["Return a response"], parentKey: parentTicket, by: Self.person)
            let spec = NodeSpec(id: "wn-\(ticket.key)", parent: parent, kind: .leaf, title: ticket.title,
                                intent: "Respond to account holders", acceptanceCriteria: ticket.acceptanceCriteria,
                                touches: [area])
            let tree = try await workspace.createWorktree(for: spec.id)
            let path = workspace.testFolder(for: spec) + "/ResponseTests.swift"
            let file = tree.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "import Testing\n".write(to: file, atomically: true, encoding: .utf8)
            let digest = Hashing.digest(ofRecordedFiles: [path], in: tree)
            try await ledger.append([
                LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: ticket.key)),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .testsRecorded(files: [path], suite: spec.testTarget)),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .testsFixed(digest: digest)),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .phaseChanged(to: .ready)),
            ])
            return spec.id
        }

        // Put a previously built and checked candidate in the queue without running unrelated earlier steps.
        func queue(_ leaf: NodeID) async throws {
            let run = "submitted-\(leaf)"
            let commit = try await workspace.head(of: workspace.worktree(for: leaf))
            try await ledger.append([
                LedgerEvent(node: leaf, by: Self.person, kind: .gateOpened(.build)),
                LedgerEvent(node: leaf, by: .agent(run: run, role: .implementer),
                            kind: .changeSubmitted(run: run, commit: commit)),
                LedgerEvent(node: leaf, by: .reconciler, kind: .phaseChanged(to: .landing)),
            ])
        }

        func openBuild(of leaf: NodeID) async throws {
            await tracker.addLabel(HarnessCommand.build.label, to: try await node(leaf).ticket, by: Self.person)
        }

        func setInstructions(_ instructions: [String: String]) async throws {
            workspace.instructions.withLock { $0 = instructions }
            for leaf in await ledger.workingState().nodes.values where leaf.spec.kind == .leaf {
                try workspace.writeInstructions(in: workspace.worktree(for: leaf.id))
            }
        }

        @discardableResult
        func round(_ reconciler: Reconciler, sourceLocation: SourceLocation = #_sourceLocation) async throws -> RoundReport {
            let result = try await withHangGuard("GH-257 reconcile round", sourceLocation: sourceLocation) {
                await reconciler.runRound(waitForAgents: true)
            }
            try #require(result.safeStop == nil, "\(result.safeStop ?? "")", sourceLocation: sourceLocation)
            return result
        }

        func runUntilChangeReviewed(_ leaf: NodeID, with reconciler: Reconciler,
                                    sourceLocation: SourceLocation = #_sourceLocation) async throws -> NodeState {
            try await withHangGuard("GH-257 review of \(leaf)", sourceLocation: sourceLocation) {
                while true {
                    let round = try await self.round(reconciler, sourceLocation: sourceLocation)
                    let node = try await self.node(leaf)
                    if node.reviews.contains(where: { $0.stage == .change }) || round.isIdle { return node }
                }
            }
        }

        func node(_ id: NodeID) async throws -> NodeState {
            try #require(await ledger.workingState().nodes[id])
        }

        func run(for role: AgentRole, on leaf: NodeID) async -> RunID? {
            await ledger.records(for: leaf).compactMap { record -> RunID? in
                guard case .runStarted(let run, let startedRole) = record.event.kind, startedRole == role else { return nil }
                return run
            }.first
        }

        func settings(for run: RunID, on leaf: NodeID) async -> AgentRunSettings? {
            guard let configuration = await ledger.workingState().runConfiguration(for: run, on: leaf) else { return nil }
            return AgentRunSettings(model: configuration.parts.model, effort: configuration.parts.effort)
        }

        func tightenings() async -> [Tightening] {
            await ledger.allRecords().compactMap { record in
                guard case .workflowSettingTightened(let setting, let pinned, let applied) = record.event.kind
                else { return nil }
                return Tightening(record.event.node, setting, pinned, applied)
            }
        }

        func expectTightenings(_ expected: [Tightening], sourceLocation: SourceLocation = #_sourceLocation) async {
            let actual = await tightenings()
            #expect(Set(actual) == Set(expected), sourceLocation: sourceLocation)
            #expect(actual.count == expected.count, "Each tightening must be recorded only once",
                    sourceLocation: sourceLocation)
        }
    }

    private final class Checkout: Workspace {
        let root: URL
        let instructions = Mutex<[String: String]>([:])

        init(root: URL) { self.root = root }

        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeInstructions(in: directory)
            return directory
        }
        func writeInstructions(in directory: URL) throws {
            for (path, contents) in instructions.withLock({ $0 }) {
                try contents.write(to: directory.appending(path: path), atomically: true, encoding: .utf8)
            }
        }
        func reviewInstructions(at path: String) async throws -> (blobID: String, contents: Data)? {
            guard let text = instructions.withLock({ $0[path] }) else { return nil }
            let contents = Data(text.utf8)
            let blob = Data("blob \(contents.count)\u{0}".utf8) + contents
            let blobID = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            return (blobID, contents)
        }
        func removeWorktree(for id: NodeID) async throws { try FileManager.default.removeItem(at: worktree(for: id)) }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            try await head(of: directory)
        }
        func head(of directory: URL) async throws -> String { "candidate-\(directory.lastPathComponent)" }
        func changedFiles(in directory: URL) async throws -> [String] {
            ["Sources/Service/\(directory.lastPathComponent).swift"]
        }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            try await ReviewContext(baseBranch: branch, commit: head(of: directory), fullDiff: "+ response",
                                    changedFiles: changedFiles(in: directory), recentChanges: [], uiEvidence: nil)
        }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { testArea + spec.id }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { try await head(of: worktree(for: id)) }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
    }

    private struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Checks passed", log: "Checks passed")
        }
    }

    private struct OwnerProbe: Owner {
        func own(_ task: AgentTask) async throws -> AgentReport { AgentReport() }
    }

    private struct UnusedPlanner: Decomposer, TestAuthor {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            Issue.record("The fixture's breakdown is already recorded")
            return Breakdown(children: [])
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            Issue.record("The fixture's acceptance tests are already fixed")
            return AgentReport()
        }
    }
}
