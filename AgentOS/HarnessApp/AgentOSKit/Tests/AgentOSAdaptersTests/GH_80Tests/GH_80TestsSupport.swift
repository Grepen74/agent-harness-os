@testable import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing
@testable import AgentOSAdapters

extension GH_80Tests {
    enum ReturnPath: String, CaseIterable {
        case failedRun, preflight, acceptanceReview, changeReview, retest
    }

    static func configJSON(_ layout: String?) -> String {
        let entry = layout.map { #","layout":"\#($0)""# } ?? ""
        return """
        {"test":{"command":"swift test","only":"--filter {suite}"},
         "leafTests":{"target":"AcceptanceTests","folder":"Tests/Acceptance"\(entry)}}
        """
    }

    static func assessment(_ layout: String?) -> ReadinessRules.Assessment {
        let files = [
            RepoConfig.path: Self.configJSON(layout),
            "Package.swift": #".testTarget(name: "AcceptanceTests")"#,
            "README.md": "# Fixture",
            "AGENTS.md": "Build and test with swift test.",
            "CONTRIBUTING.md": "## Definition of Done\nTests pass.",
            ".github/CODEOWNERS": "* @maintainer",
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "base", files: Array(files.keys), contents: files)
        return ReadinessRules.assess(snapshot, harness: HarnessSettings(), baseline: Baseline(
            commit: "base", passed: true, summary: "Passed", seconds: 1, log: nil))
    }

    static func layoutSetting(_ policy: EffectivePolicy) throws -> EffectiveSetting {
        let rows = policy.settings.filter { $0.name.localizedCaseInsensitiveContains("layout") }
        #expect(rows.count == 1, "The Policy pane needs one unambiguous layout setting.")
        return try #require(rows.first)
    }

    @MainActor
    static func policyText(_ policy: EffectivePolicy) throws -> String {
        let model = HarnessViewModel()
        model.policy = policy
        return try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1_100, height: 650))
    }

    static func hasLine(_ value: String, in text: String) -> Bool {
        text.components(separatedBy: .newlines).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == value.lowercased()
        }
    }

    @MainActor
    static func hasSource(_ source: String, row: String, in text: String) -> Bool {
        Self.hasLine(source, in: text) || RenderedUI.shows(row + source, in: text)
    }

    static func choices(in ledger: Ledger, node: NodeID) async throws -> [LeafTestLayout] {
        await ledger.records(for: node).compactMap {
            guard case .leafTestLayoutChosen(let layout) = $0.event.kind else { return nil }
            return layout
        }
    }

    static func spec(_ id: NodeID, kind: NodeKind = .leaf, title: String = "Remember the test layout") -> NodeSpec {
        NodeSpec(id: id, kind: kind, title: title, intent: "Keep acceptance tests stable",
                 acceptanceCriteria: ["The layout stays chosen"], touches: ["Engine"])
    }

    static func withFixture(_ operation: @escaping @Sendable (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "GH-80-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await withHangGuard("GH-80 fixture operation") {
            try await operation(Fixture(root))
        }
    }

    final class Fixture: Sendable {
        let leafKey = "GH-80"
        let leafID = "wn-GH-80"
        let parentID = "wn-GH-80-parent"
        let root: URL
        let ledgerURL: URL
        let ledger: Ledger
        let author: Author
        let tracker = Tracker()
        let preflight = Preflight()
        let reviewer = TestReviewer()
        let services: Services

        init(_ root: URL) throws {
            self.root = root
            ledgerURL = root.appending(path: "ledger.jsonl")
            ledger = try Ledger(store: FileLedgerStore(fileURL: ledgerURL))
            author = Author(ledgerURL)
            services = Services(root: root)
        }

        func reconciler(_ layout: String?, ledger selectedLedger: Ledger? = nil, withReview: Bool = false) -> Reconciler {
            var policy = GH_80Tests.assessment(layout).policy.policy
            policy.review.level = withReview ? .agent : .none
            var team = AgentTeam(name: "GH-80", decomposer: services, testAuthor: author, implementer: services)
            if withReview { team.reviewer = reviewer }
            return Reconciler(
                ledger: selectedLedger ?? ledger, tracker: tracker, external: services, workspace: services,
                artifacts: services, checks: services, team: team, policy: policy, acceptanceTestPreflight: preflight)
        }

        func seed() async throws {
            try await record([
                .nodeCreated(spec: GH_80Tests.spec(leafID), ticket: leafKey), .gateOpened(.breakdown),
            ], by: .human("Planner"))
        }

        func record(_ kinds: [EventKind], in selectedLedger: Ledger? = nil, node: NodeID? = nil,
                    by: Participant = .reconciler) async throws {
            try await (selectedLedger ?? ledger).append(kinds.map {
                LedgerEvent(node: node ?? leafID, by: by, kind: $0)
            })
        }

        func authorOnce(_ reconciler: Reconciler, ledger selectedLedger: Ledger? = nil,
                        node id: NodeID? = nil) async throws {
            let node = try #require(await (selectedLedger ?? ledger).workingState().nodes[id ?? leafID])
            _ = try await reconciler.authorTests(node)
        }

        func settle(_ reconciler: Reconciler) async throws {
            while true {
                try Task.checkCancellation()
                let report = await reconciler.runRound(waitForAgents: true)
                try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                if report.isIdle { return }
            }
        }

        func returnFromChangeReview(_ reconciler: Reconciler) async throws {
            let result = ReviewResult(passed: false, findings: [], testFindings: ["Add the missing boundary example"])
            try await record([
                .runStarted(run: "change-review", role: .implementer),
                .reviewRecorded(ReviewRecord(stage: .change, result: result, commit: "candidate", uiEvidence: nil)),
            ])
            let node = try #require(await ledger.workingState().nodes[leafID])
            _ = try await reconciler.returnReviewFindings(
                result, stage: .change, node: node, run: "change-review", directory: services.worktree(for: leafID))
            #expect(await ledger.workingState().nodes[leafID]?.phase == .specified)
        }

        func seedParent() async throws {
            let parent = GH_80Tests.spec(parentID, kind: .composite, title: "Greeting features")
            let children = [
                ChildProposal(title: "Keep greeting", acceptanceCriteria: ["Greeting is shown"], touches: ["Engine"]),
                ChildProposal(title: "Old farewell", acceptanceCriteria: ["Old farewell is shown"], touches: ["Engine"]),
            ]
            try await record([
                .nodeCreated(spec: parent, ticket: "GH-80-parent"), .gateOpened(.breakdown),
                .previewRecorded(ticket: "GH-80-parent", number: 1, specHash: parent.specHash,
                                 proposal: Planner.childSpecs(parent: parent, proposals: children)),
            ], node: parentID, by: .human("Planner"))
        }

        func seedReplanPreview() async throws {
            let state = await ledger.workingState()
            let parent = try #require(state.nodes[parentID])
            let ticket = AgentOSCore.Ticket(key: parent.ticket, title: parent.spec.title, description: parent.spec.intent,
                                           acceptanceCriteria: parent.spec.acceptanceCriteria, createdBy: .human("Planner"))
            let current = reconciler("feature")
            _ = try await current.replan(parent, ticket: ticket, by: "Planner")
            let children = [
                ChildProposal(title: "Keep greeting", acceptanceCriteria: ["Greeting is shown"], touches: ["Engine"]),
                ChildProposal(title: "New farewell", acceptanceCriteria: ["New farewell is shown"], touches: ["Engine"]),
            ]
            let spec = try #require(await ledger.workingState().nodes[parentID]?.spec)
            try await record([
                .gateOpened(.breakdown),
                .previewRecorded(ticket: parent.ticket, number: 2, specHash: spec.specHash,
                                 proposal: Planner.childSpecs(parent: spec, proposals: children)),
            ], node: parentID, by: .human("Planner"))
        }

        func breakDown(_ reconciler: Reconciler) async throws {
            let state = await ledger.workingState()
            _ = try await reconciler.breakDown(try #require(state.nodes[parentID]), in: state)
        }
    }

    struct Observation: Sendable {
        let taskLayout: LeafTestLayout
        let nodeLayout: LeafTestLayout
        let choices: [LeafTestLayout]
        let claimed: Bool
    }

    actor Author: TestAuthor {
        let ledgerURL: URL
        private var shouldFail = false
        private(set) var observations: [Observation] = []

        init(_ ledgerURL: URL) { self.ledgerURL = ledgerURL }
        func failNext(_ value: Bool) { shouldFail = value }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            let ledger = try Ledger(store: FileLedgerStore(fileURL: ledgerURL))
            let node = try #require(await ledger.workingState().nodes[task.spec.id])
            observations.append(Observation(
                taskLayout: task.leafTestLayout, nodeLayout: node.leafTestLayout,
                choices: try await GH_80Tests.choices(in: ledger, node: node.id),
                claimed: node.activeRun?.run == task.run && node.activeRun?.role == .testAuthor))
            if shouldFail {
                shouldFail = false
                throw AgentFailure("Fixture's first test-author run stopped")
            }
            let file = task.directory.appending(path: task.testFolder + "/" + task.spec.testTarget + ".swift")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try """
            import Testing
            \(task.leafTestLayout == .feature ? "// Ticket: \(node.ticket)\n" : "")@Suite struct \(task.spec.testTarget) {
                @Test func remembersTheLayout() { #expect(true) }
            }
            // Fixture revision \(observations.count)
            """.write(to: file, atomically: true, encoding: .utf8)
            return AgentReport()
        }
    }

    actor Preflight: AcceptanceTestPreflight {
        private var shouldReject = false
        private(set) var calls = 0
        func rejectNext(_ value: Bool) { shouldReject = value }
        func compileTests(in directory: URL, testFolder: String, expectedAPI: [String]) -> AcceptanceTestPreflightResult {
            calls += 1
            if shouldReject {
                shouldReject = false
                return .diagnostics([CompilerDiagnostic(
                    file: testFolder + "/Fixture.swift", line: 2, message: "Fix the fixture's test declaration",
                    classification: .testAuthorMistake)], fullLog: "Fixture compiler feedback")
            }
            return .compiled
        }
    }

    actor TestReviewer: Reviewer {
        private var shouldReject = false
        private(set) var calls = 0
        func rejectNext(_ value: Bool) { shouldReject = value }
        func review(_ request: ReviewRequest) -> ReviewResult {
            calls += 1
            let rejecting = shouldReject
            shouldReject = false
            return ReviewResult(passed: !rejecting, findings: rejecting ? ["Add the missing edge case"] : [])
        }
    }

    actor Tracker: TrackerAdapter {
        private var signals: [Signal] = []
        func request(_ command: HarnessCommand, on key: String) {
            signals.append(Signal(ticket: key, command: command, setBy: .human("Planner")))
        }
        func pendingSignals() -> [Signal] { signals }
        func ticket(_ key: String) -> AgentOSCore.Ticket? {
            AgentOSCore.Ticket(key: key, title: "Remember the test layout", description: "Keep acceptance tests stable",
                              acceptanceCriteria: ["The layout stays chosen"], createdBy: .human("Planner"))
        }
        func consume(_ signal: Signal, reply: String) {
            signals.removeAll { $0.ticket == signal.ticket && $0.command == signal.command }
        }
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) -> String { spec.id }
        func comment(on key: String, _ text: String) {}
        func setStatus(of key: String, to status: String) {}
    }

    struct Services: Workspace, ExternalDependencySource, ArtifactStore, CheckRunner, Decomposer, Implementer {
        let root: URL
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "fixture/\(id)" }
        func worktree(for id: NodeID) -> URL { root.appending(path: "worktrees/" + id) }
        func createWorktree(for id: NodeID) async throws -> URL {
            let directory = worktree(for: id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { "test-commit" }
        func head(of directory: URL) async throws -> String { "test-commit" }
        func changedFiles(in directory: URL) async throws -> [String] {
            let folder = GH_80Tests.spec(directory.lastPathComponent).testTarget
            return ["Tests/Acceptance/\(folder)/\(folder).swift"]
        }
        var testArea: String { "Tests/Acceptance/" }
        func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String { throw AgentFailure("Unexpected landing") }
        func existingComponents() -> [String] { ["Engine"] }
        func prepareBuild(in directory: URL) async throws {}
        func deliveredKeys() async -> Set<String> { [] }
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            let file = root.appending(path: "artifacts/" + name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file)
            return StoredArtifact(path: file.path, sha256: Hashing.sha256(contents))
        }
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            Issue.record("GH-80 does not build implementations")
            return CheckOutput(passed: false, summary: "Unexpected implementation checks", log: "")
        }
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("GH-80 breakdowns must use their recorded previews")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("GH-80 never opens the build gate")
        }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            ReviewContext(baseBranch: branch, commit: "test-commit", fullDiff: "fixture tests",
                          changedFiles: try await changedFiles(in: directory), recentChanges: [], uiEvidence: nil)
        }
    }

    static func historicalRecords() throws -> [RecordedEvent] {
        // Historical wire payloads, hashed independently of today's EventKind/NodeSpec encoders.
        let text = """
        [
          {"id":"00000000-0000-0000-0000-000000000080","node":"wn-GH-80","by":{"human":{"_0":"Planner"}},
           "at":"2025-01-01T00:00:00Z","kind":{"nodeCreated":{"ticket":"GH-80","spec":{
             "id":"wn-GH-80","kind":"leaf","title":"Remember the test layout","intent":"Keep acceptance tests stable",
             "acceptanceCriteria":["The layout stays chosen"],"touches":["Engine"],"dependsOn":[],"profile":"simple-app"}}}},
          {"id":"00000000-0000-0000-0000-000000000081","node":"wn-GH-80","by":{"human":{"_0":"Planner"}},
           "at":"2025-01-01T00:00:01Z","kind":{"gateOpened":{"_0":"breakdown"}}},
          {"id":"00000000-0000-0000-0000-000000000082","node":"wn-GH-80","by":{"reconciler":{}},
           "at":"2025-01-01T00:00:02Z","kind":{"runStarted":{"run":"old-author","role":"testAuthor"}}},
          {"id":"00000000-0000-0000-0000-000000000083","node":"wn-GH-80","by":{"reconciler":{}},
           "at":"2025-01-01T00:00:03Z","kind":{"runFinished":{"run":"old-author","outcome":"tests written"}}},
          {"id":"00000000-0000-0000-0000-000000000084","node":"wn-GH-80","by":{"reconciler":{}},
           "at":"2025-01-01T00:00:04Z","kind":{"testsFixed":{"digest":"historical-tests"}}},
          {"id":"00000000-0000-0000-0000-000000000085","node":"wn-GH-80","by":{"reconciler":{}},
           "at":"2025-01-01T00:00:05Z","kind":{"phaseChanged":{"to":"ready"}}},
          {"id":"00000000-0000-0000-0000-000000000086","node":"wn-GH-80","by":{"reconciler":{}},
           "at":"2025-01-01T00:00:06Z","kind":{"flagSet":{"_0":"escalated","reason":"Please rewrite these tests"}}}
        ]
        """
        let events = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        var previous = RecordedEvent.genesisHash
        return try events.enumerated().map { position, event in
            var object: [String: Any] = ["position": position, "previousHash": previous, "event": event]
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            previous = Hashing.sha256(bytes)
            object["hash"] = previous
            return try Hashing.decoder().decode(RecordedEvent.self, from: JSONSerialization.data(withJSONObject: object))
        }
    }
}
