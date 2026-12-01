import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_191Tests {
    enum BlockerProgress: CaseIterable, Sendable {
        case checking, inReview, landing
    }

    static func withFixture(
        perRequirement: Bool, slots: Int = 2,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "GH191-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let result: Result<Void, any Error>
        do {
            let fixture = try Fixture(root: root, perRequirement: perRequirement, slots: slots)
            do {
                try await body(fixture)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            try await withHangGuard("drain the fixture's reconciler") {
                await fixture.reconciler.shutdown(reason: "GH-191 fixture finished")
            }
        } catch {
            try FixtureFolder.remove(root)
            throw error
        }
        try FixtureFolder.remove(root)
        try result.get()
    }

    enum Transition: Equatable {
        case started(waitingFor: NodeID, paths: [String], components: [String])
        case ended(waitingFor: NodeID, paths: [String], components: [String])

        static func started(_ hold: OverlapHold) -> Self {
            .started(waitingFor: hold.waitingFor, paths: hold.paths, components: hold.components)
        }

        static func ended(_ hold: OverlapHold) -> Self {
            .ended(waitingFor: hold.waitingFor, paths: hold.paths, components: hold.components)
        }
    }

    struct Fixture: Sendable {
        let store: FileLedgerStore
        let ledger: Ledger
        let reconciler: Reconciler
        let implementer = GatedImplementer()
        private let tracker = LocalTracker(project: "GH", store: nil)
        private let workspace: FixtureWorkspace
        private let policy: Policy
        private let artifacts: FileArtifactStore

        init(root: URL, perRequirement: Bool, slots: Int) throws {
            store = FileLedgerStore(fileURL: root.appending(path: "ledger.jsonl"))
            ledger = try Ledger(store: store)
            workspace = FixtureWorkspace(root: root, usesPerRequirementBranches: perRequirement)
            policy = Policy(maxParallelAgents: slots, avoidOverlappingWork: true)
            artifacts = FileArtifactStore(directory: root.appending(path: "artifacts"))
            reconciler = Self.runner(ledger: ledger, tracker: tracker, workspace: workspace,
                                     artifacts: artifacts, implementer: implementer, policy: policy)
        }

        private static func runner(
            ledger: Ledger, tracker: LocalTracker, workspace: FixtureWorkspace,
            artifacts: FileArtifactStore, implementer: GatedImplementer, policy: Policy
        ) -> Reconciler {
            let unused = Unused()
            return Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                              external: unused, workspace: workspace, artifacts: artifacts, checks: unused,
                              team: AgentTeam(name: "GH-191", decomposer: unused,
                                              testAuthor: unused, implementer: implementer),
                              policy: policy)
        }

        func makeReconciler(ledger: Ledger) -> Reconciler {
            Self.runner(ledger: ledger, tracker: tracker, workspace: workspace,
                        artifacts: artifacts, implementer: implementer, policy: policy)
        }

        func ticketKey(for id: NodeID) -> String { String(id.dropFirst("wn-".count)) }

        func createTicket(under parent: NodeID?) async -> Ticket {
            await tracker.createTicket(title: "Overlap fixture", description: "", acceptanceCriteria: [],
                                       parentKey: parent.map(ticketKey), by: .human("Operator"))
        }

        private func create(
            _ kind: NodeKind, under parent: NodeID?, paths: [String], touches: [String], dependsOn: [String] = [],
            ticket existingTicket: Ticket? = nil
        ) async throws -> NodeSpec {
            let ticket: Ticket
            if let existingTicket {
                ticket = existingTicket
            } else {
                ticket = await createTicket(under: parent)
            }
            let spec = NodeSpec(id: "wn-\(ticket.key)", parent: parent, kind: kind, title: ticket.title,
                                intent: "Exercise overlap scheduling", acceptanceCriteria: ["Build the leaf"],
                                touches: touches, predictedPaths: paths, dependsOn: dependsOn)
            try await record(spec.id, [.nodeCreated(spec: spec, ticket: ticket.key)])
            return spec
        }

        func split(under parent: NodeID? = nil) async throws -> NodeID {
            let spec = try await create(.composite, under: parent, paths: [], touches: [])
            try await record(spec.id, [.phaseChanged(to: .split)])
            return spec.id
        }

        func blockingLeaf(
            under parent: NodeID? = nil, match: Match = .paths,
            progress: BlockerProgress = .inReview, ticket: Ticket? = nil
        ) async throws -> NodeID {
            let spec = try await create(.leaf, under: parent, paths: match.blockerPaths,
                                        touches: match.blockerTouches, ticket: ticket)
            let commit = "candidate-\(spec.id)"
            var events: [EventKind] = [.changeSubmitted(run: "builder-\(spec.id)", commit: commit)]
            if let files = match.actualFiles { events.append(.actualChangedFilesRecorded(files: files)) }
            // A verifier claim keeps checking and landing blockers from advancing during the round.
            switch progress {
            case .checking:
                events += [.phaseChanged(to: .checking), .runStarted(run: "verifier-\(spec.id)", role: .verifier)]
            case .inReview:
                events += [.phaseChanged(to: .landing), .humanReviewRequested(commit: commit)]
            case .landing:
                events += [.phaseChanged(to: .landing), .runStarted(run: "verifier-\(spec.id)", role: .verifier)]
            }
            try await record(spec.id, events)
            return spec.id
        }

        func ready(
            under parent: NodeID? = nil, match: Match = .paths, paths: [String]? = nil, dependsOn: [String] = []
        ) async throws -> NodeID {
            let spec = try await create(.leaf, under: parent, paths: paths ?? match.leafPaths,
                                        touches: match.leafTouches, dependsOn: dependsOn)
            let tests = workspace.worktree(for: spec.id).appending(path: workspace.testFolder(for: spec))
            try await record(spec.id, [.testsFixed(digest: Hashing.digest(of: tests)), .phaseChanged(to: .ready)])
            try await ledger.append([LedgerEvent(node: spec.id, by: .human("Operator"), kind: .gateOpened(.build))])
            return spec.id
        }

        func record(_ node: NodeID, _ events: [EventKind]) async throws {
            try await ledger.append(events.map { LedgerEvent(node: node, by: .reconciler, kind: $0) })
        }

        func round(waitForAgents: Bool = true, using runner: Reconciler? = nil) async throws {
            let runner = runner ?? reconciler
            let report = try await withHangGuard("run reconciliation") {
                await runner.runRound(waitForAgents: waitForAgents)
            }
            try #require(report.safeStop == nil, "Reconciliation safe-stopped: \(report.safeStop ?? "")")
        }

        func transitions(for leaf: NodeID, in source: Ledger? = nil) async -> [Transition] {
            await (source ?? ledger).records(for: leaf).compactMap { record in
                switch record.event.kind {
                case .overlapHoldStarted(let blocker, let paths, let components):
                    .started(waitingFor: blocker, paths: paths, components: components)
                case .overlapHoldEnded(let blocker, let paths, let components):
                    .ended(waitingFor: blocker, paths: paths, components: components)
                default: nil
                }
            }
        }

        func buildRuns(for leaf: NodeID, in source: Ledger? = nil) async -> [RunID] {
            await (source ?? ledger).records(for: leaf).compactMap { record in
                guard case .runStarted(let run, .implementer) = record.event.kind else { return nil }
                return run
            }
        }

        func holdComments(on leaf: NodeID) async -> [String] {
            await tracker.ticket(ticketKey(for: leaf))?.comments.map(\.text)
                .filter { $0.hasPrefix("Waiting for ") && $0.contains(" to land:") } ?? []
        }

        @discardableResult
        func expectHoldComment(on leaf: NodeID, naming hold: OverlapHold) async throws -> String {
            let comments = await holdComments(on: leaf)
            try #require(comments.count == 1, "Expected one hold explanation, got \(comments)")
            let comment = try #require(comments.first)
            #expect(comment.contains("Waiting for \(ticketKey(for: hold.waitingFor)) to land:"))
            for detail in hold.paths + hold.components { #expect(comment.contains(detail)) }
            #expect(comment.contains("starts by itself"))
            #expect(comment.contains("stops being in progress"))
            #expect(comment.contains("Nothing needs to be done"))
            return comment
        }

        func reopenWithLegacyHold(on leaf: NodeID, hold: OverlapHold) async throws -> Ledger {
            let previous = try #require(await ledger.allRecords().last)
            // Write the pre-change wire payload and hash, not an EventKind encoded by the code under test.
            let event: [String: Any] = [
                "at": "2026-01-01T00:00:00Z",
                "by": ["reconciler": [String: String]()],
                "id": "00000000-0000-0000-0000-000000000191",
                "kind": ["overlapHoldStarted": [
                    "waitingFor": hold.waitingFor, "paths": hold.paths, "components": hold.components,
                ]],
                "node": leaf,
            ]
            let format: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
            var line: [String: Any] = ["position": previous.position + 1, "previousHash": previous.hash, "event": event]
            line["hash"] = Hashing.sha256(try JSONSerialization.data(withJSONObject: line, options: format))
            var bytes = try Data(contentsOf: store.fileURL)
            bytes.append(try JSONSerialization.data(withJSONObject: line, options: format))
            bytes.append(0x0A)
            try bytes.write(to: store.fileURL)
            return try Ledger(store: store)
        }
    }

    struct BuildBarrier: Sendable {
        let entered = TestGate()
        let release = TestGate()
    }

    actor GatedImplementer: Implementer {
        private var barriers: [NodeID: BuildBarrier] = [:]

        func pause(_ id: NodeID, at barrier: BuildBarrier) { barriers[id] = barrier }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            if let barrier = barriers.removeValue(forKey: task.spec.id) {
                barrier.entered.open()
                try await barrier.release.wait()
            }
            return AgentReport()
        }
    }

    private struct FixtureWorkspace: Workspace {
        let root: URL
        let usesPerRequirementBranches: Bool

        func prepare() async throws {}
        // Nil also means a per-requirement branch already exists, so there is no creation event to record.
        func prepareRequirementBranch(for requirement: NodeIdentity, leaves: [NodeID]) async throws -> String? { nil }
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL { worktree(for: id) }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            try await head(of: directory)
        }
        func head(of directory: URL) async throws -> String { "commit-\(directory.lastPathComponent)" }
        func changedFiles(in directory: URL) async throws -> [String] { ["Sources/Engine/\(directory.lastPathComponent).swift"] }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { throw AgentFailure("Unexpected landing of \(id)") }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
    }

    private struct Unused: Decomposer, TestAuthor, ExternalDependencySource, CheckRunner {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("Unexpected breakdown")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("Unexpected test-author run")
        }
        func deliveredKeys() async -> Set<String> { [] }
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture checks passed", log: "")
        }
    }
}
