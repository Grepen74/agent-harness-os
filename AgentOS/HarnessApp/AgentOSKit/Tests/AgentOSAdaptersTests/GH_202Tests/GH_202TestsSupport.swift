import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_202Tests {
    enum Scenario: CaseIterable, Sendable {
        case enforce, warn, failedRun

        // The adapter reports effective decisions after policy evaluation. Identical warnings
        // here represent separate tool calls, not retries of a ledger write.
        var hits: [GuardHit] {
            switch self {
            case .enforce, .failedRun: [GH_202Tests.lockedDenial, GH_202Tests.scopeWarning, GH_202Tests.otherDenial]
            case .warn: [GH_202Tests.lockedWarning, GH_202Tests.scopeWarning, GH_202Tests.lockedWarning]
            }
        }
    }

    static let node = NodeSpec(
        id: "wn-guard-fixture", parent: nil, kind: .leaf, title: "Record guard hits", intent: "Keep an audit trail",
        acceptanceCriteria: ["Remember guard hits"], touches: ["Engine"])
    static let otherNode = NodeSpec(
        id: "wn-other-fixture", parent: nil, kind: .leaf, title: "Other work", intent: "Separate audit trail",
        acceptanceCriteria: ["Keep history separate"])
    static let run: RunID = "run-maple"
    static let otherRun: RunID = "run-cedar"
    static let lockedDenial = GuardHit(
        rule: "Locked tests", target: "Tests/Check.swift", decision: .deny,
        reason: "Report a broken test instead.")
    static let lockedWarning = GuardHit(
        rule: "Locked tests", target: "Tests/Check.swift", decision: .warn,
        reason: "Report a broken test instead.")
    static let scopeWarning = GuardHit(
        rule: "Predicted paths", target: "Sources/Extra.swift", decision: .warn,
        reason: "This file is outside the predicted paths.")
    static let otherDenial = GuardHit(
        rule: "Protected path", target: "Policies/Protected.json", decision: .deny,
        reason: "Ask a person to change this path.")

    static func decisionWords(_ decision: GuardHit.Decision) -> [String] {
        switch decision {
        case .deny: ["deny", "denied", "denial"]
        case .warn: ["warn"]
        }
    }

    static func created(_ spec: NodeSpec) -> LedgerEvent {
        Self.event(spec.id, .nodeCreated(spec: spec, ticket: spec.id))
    }

    static func event(_ node: NodeID, _ kind: EventKind) -> LedgerEvent {
        LedgerEvent(node: node, by: .reconciler, kind: kind)
    }

    static func guardEntries(in records: [RecordedEvent]) -> [(node: NodeID?, run: RunID, hit: GuardHit)] {
        records.compactMap {
            guard case .guardHitRecorded(let run, let hit) = $0.event.kind else { return nil }
            return ($0.event.node, run, hit)
        }
    }

    static var otherHistory: [LedgerEvent] {
        [
            Self.created(Self.otherNode),
            Self.event(Self.otherNode.id, .runStarted(run: Self.otherRun, role: .implementer)),
            Self.event(Self.otherNode.id, .guardHitRecorded(run: Self.otherRun, hit: Self.otherDenial)),
            Self.event(Self.otherNode.id, .runFinished(run: Self.otherRun, outcome: "failed")),
        ]
    }

    static func seedHistory(in ledger: Ledger) async throws {
        try await ledger.append([
            Self.created(Self.node),
            Self.event(Self.node.id, .runStarted(run: Self.run, role: .implementer)),
            Self.event(Self.node.id, .guardHitRecorded(run: Self.run, hit: Self.lockedDenial)),
        ] + Self.otherHistory + [
            Self.event(Self.node.id, .guardHitRecorded(run: Self.run, hit: Self.scopeWarning)),
            Self.event(Self.node.id, .runFinished(run: Self.run, outcome: "failed")),
        ])
    }

    static func implement(_ scenario: Scenario, ledger: Ledger, in directory: URL) async throws -> [RunID] {
        let driver = Driver(hits: scenario.hits, failsAfterHits: scenario == .failedRun)
        let workspace = FixtureWorkspace(root: directory)
        let worktree = try await workspace.createWorktree(for: Self.node.id)
        let tests = worktree.appending(path: workspace.testFolder(for: Self.node))
        try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
        try "// Locked fixture tests\n".write(
            to: tests.appending(path: "Check.swift"), atomically: true, encoding: .utf8)
        try await ledger.append([
            Self.created(Self.node),
            LedgerEvent(node: Self.node.id, by: .human("Fixture operator"), kind: .gateOpened(.breakdown)),
            Self.event(Self.node.id, .testsFixed(digest: Hashing.digest(of: tests))),
            Self.event(Self.node.id, .phaseChanged(to: .ready)),
            LedgerEvent(node: Self.node.id, by: .human("Fixture operator"), kind: .gateOpened(.build)),
        ])
        try await Self.runRound(Self.reconciler(ledger: ledger, workspace: workspace, driver: driver))
        let runs = await driver.implementationRuns
        try #require(!runs.isEmpty, "The fixture must exercise the implementation adapter.")
        return runs
    }

    static func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GH-202-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func removeFixture(_ directory: URL) {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record("Couldn't remove the GH-202 fixture: \(error)") }
    }

    static func reconciler(ledger: Ledger, workspace: FixtureWorkspace, driver: Driver) -> Reconciler {
        var team = AgentTeam(name: "GH-202 fixture", decomposer: driver, testAuthor: driver, implementer: driver)
        team.diagnoser = driver
        return Reconciler(
            ledger: ledger, tracker: LocalTrackerAdapter(tracker: LocalTracker(store: nil)), external: NoExternal(),
            workspace: workspace, artifacts: FileArtifactStore(directory: workspace.root.appending(path: "artifacts")),
            checks: PassingChecks(), team: team)
    }

    static func runRound(_ reconciler: Reconciler) async throws {
        let round = try await withHangGuard("GH-202 reconciler round") {
            await reconciler.runRound(waitForAgents: true)
        }
        try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
    }

    actor Driver: Decomposer, TestAuthor, Implementer, Diagnoser {
        static let failure = "Fixture agent exited after reporting its guard hits"
        let hits: [GuardHit]
        let failsAfterHits: Bool
        private(set) var implementationRuns: [RunID] = []
        private(set) var diagnosisRequests: [DiagnosisRequest] = []

        init(hits: [GuardHit] = [], failsAfterHits: Bool = false) {
            self.hits = hits
            self.failsAfterHits = failsAfterHits
        }

        func implement(_ task: AgentTask) throws -> AgentReport {
            let recording = try #require(AgentRunRecording.current, "The run must have a reporting context.")
            implementationRuns.append(task.run)
            for hit in hits { recording.record(guardHit: hit) }
            if failsAfterHits { throw AgentFailure(Self.failure) }
            return AgentReport()
        }

        func diagnose(_ request: DiagnosisRequest) -> Diagnosis {
            diagnosisRequests.append(request)
            return Diagnosis(cause: "Fixture diagnosis", nextStep: "Review the guard hits.")
        }

        func proposeChildren(_ request: BreakdownRequest) throws -> Breakdown {
            throw AgentFailure("The fixture does not decompose nodes.")
        }

        func writeAcceptanceTests(_ task: AgentTask) throws -> AgentReport {
            throw AgentFailure("The fixture does not write acceptance tests.")
        }
    }

    struct FixtureWorkspace: Workspace {
        let root: URL
        var testArea: String { "Tests/" }
        var agentContext: String { "" }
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
        func changedFiles(in directory: URL) async throws -> [String] { ["Engine/Fixture.swift"] }
        func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { "landed" }
        func existingComponents() -> [String] { ["Engine"] }
        func prepareBuild(in directory: URL) async throws {}
    }

    private struct NoExternal: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }

    private struct PassingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture passed", log: "")
        }
    }
}
