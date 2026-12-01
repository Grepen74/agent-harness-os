import AgentOSCore
import Foundation
import Testing

extension GH_82Tests {
    final class Fixture: Sendable {
        let directory: URL
        let ledger: Ledger
        let tracker = Tracker()
        let calls = Calls()
        let workspace: MemoryWorkspace
        let reconciler: Reconciler
        let spec = NodeSpec(
            id: "wn-GH-53", parent: nil, kind: .leaf, title: "Refill available slots",
            intent: "Acceptance fixture for feature-layout structural checks",
            acceptanceCriteria: ["An available slot is refilled"], touches: ["Engine"]
        )

        init(compilerMistake: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH-82-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            ledger = try Ledger()
            workspace = MemoryWorkspace(root: directory)
            let agents = Agents(workspace: workspace, calls: calls)
            var team = AgentTeam(name: "GH-82", decomposer: agents, testAuthor: agents, implementer: agents)
            team.reviewer = ReviewSpy(calls: calls)
            var policy = Policy(guesswork: .autonomous)
            policy.review.level = .agent
            policy.review.maxRounds = 2
            reconciler = Reconciler(
                ledger: ledger, tracker: tracker, external: NoExternalDependencies(),
                workspace: workspace, artifacts: Artifacts(), checks: Checks(), team: team, policy: policy,
                acceptanceTestPreflight: CompileSpy(calls: calls, mistake: compilerMistake)
            )
        }

        func seed(layout: LeafTestLayout, submission: Submission, earlierReview: Bool = false) async throws {
            await workspace.replace(submission)
            try await workspace.writeFiles(in: directory)
            var kinds: [EventKind] = [
                .nodeCreated(spec: spec, ticket: "GH-53"),
                .leafTestLayoutChosen(layout: layout),
                .testsRecorded(files: submission.own.keys.sorted(), suite: "SlotRefillTests"),
            ]
            if earlierReview {
                kinds += [
                    .runStarted(run: "earlier-author", role: .testAuthor),
                    .runFinished(run: "earlier-author", outcome: "returned tests"),
                    .reviewRecorded(ReviewRecord(
                        stage: .acceptanceTests,
                        result: ReviewResult(passed: false, findings: ["Prove the refill behavior"]),
                        commit: "earlier-tests", uiEvidence: nil
                    )),
                ]
            }
            try await ledger.append(kinds.map { LedgerEvent(node: spec.id, by: .reconciler, kind: $0) })
            try await ledger.append([
                LedgerEvent(node: spec.id, by: .human("Test fixture"), kind: .gateOpened(.build)),
            ])
        }

        func node() async throws -> NodeState {
            try #require(await ledger.workingState().nodes[spec.id])
        }

        func runAuthor() async throws -> NodeState {
            let report = await reconciler.runRound(waitForAgents: true)
            try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
            try #require(!report.hasRunningAgents, "The author round must finish before inspecting its outcome")
            return try await node()
        }

        func expectReturned(before: NodeState, after: NodeState) async {
            #expect(after.phase == .specified, "Invalid acceptance tests must return to the test author")
            #expect(after.testsDigest == nil, "A rejected candidate must not lock acceptance tests")
            #expect(after.activeRun == nil)
            #expect(after.flags[.escalated] == nil)
            #expect(after.flags[.needsInput] == nil)
            #expect(after.reviews == before.reviews, "Structural failures must not spend or reset review rounds")
            #expect(await calls.reviewRounds.isEmpty, "A structurally invalid suite must never reach the reviewer")
            #expect(after.latestTestFeedback?.isEmpty == false, "The rerun needs actionable structural feedback")
            #expect(await tracker.comments.contains {
                let text = $0.lowercased()
                return text.contains("test author") || text.contains("test-author")
            })
        }

        func expectReviewed(_ after: NodeState) async {
            #expect(after.phase == .ready)
            #expect(after.testsDigest != nil)
            #expect(after.flags[.escalated] == nil)
            #expect(after.flags[.needsInput] == nil)
            #expect(await calls.events == ["author", "preflight", "review"])
            #expect(await calls.reviewRounds.count == 1)
            #expect(after.reviews.last?.stage == .acceptanceTests)
            #expect(after.reviews.last?.result.passed == true)
        }

        func removeFiles() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Couldn't clean GH-82 fixture: \(error)") }
        }
    }

    actor Calls {
        private(set) var events: [String] = []
        private(set) var reviewRounds: [Int] = []
        private(set) var authorFeedback: [String] = []
        func author(_ feedback: String?) {
            events.append("author")
            authorFeedback.append(feedback ?? "")
        }
        func preflight() { events.append("preflight") }
        func review(_ round: Int) {
            events.append("review")
            reviewRounds.append(round)
        }
    }

    actor MemoryWorkspace: Workspace {
        nonisolated let root: URL
        private var submission = Submission(own: [:])
        private var commits = 0

        init(root: URL) { self.root = root }
        func replace(_ submission: Submission) { self.submission = submission }
        func writeFiles(in directory: URL) throws {
            for (path, contents) in submission.other.merging(submission.own, uniquingKeysWith: { _, own in own }) {
                let file = directory.appending(path: path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: file, atomically: true, encoding: .utf8)
            }
        }
        func prepare() async throws {}
        nonisolated func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        nonisolated func worktree(for id: NodeID) -> URL { root }
        func createWorktree(for id: NodeID) async throws -> URL { root }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            commits += 1
            return "tests-\(commits)"
        }
        func head(of directory: URL) async throws -> String { "tests-\(commits)" }
        func changedFiles(in directory: URL) async throws -> [String] { submission.changedFiles }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            ReviewContext(
                baseBranch: branch, commit: "tests-\(commits)", fullDiff: "fixture diff",
                changedFiles: submission.changedFiles, recentChanges: [], uiEvidence: nil
            )
        }
        nonisolated var testArea: String { "Tests/" }
        nonisolated func testFolder(for spec: NodeSpec) -> String { "Tests/Acceptance/Behavior" }
        nonisolated var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func landOnMain(_ id: NodeID) async throws -> String {
            throw AgentFailure("GH-82 fixture must stop before landing")
        }
        nonisolated func existingComponents() -> [String] { ["Engine"] }
        func prepareBuild(in directory: URL) async throws {}
    }

    struct Agents: Decomposer, TestAuthor, Implementer {
        let workspace: MemoryWorkspace
        let calls: Calls
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("GH-82 fixture already defines a leaf")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            await calls.author(task.previousFailure)
            try await workspace.writeFiles(in: task.directory)
            return AgentReport()
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("GH-82 fixture must stop before implementation")
        }
    }

    struct CompileSpy: AcceptanceTestPreflight {
        let calls: Calls
        let mistake: Bool
        func compileTests(
            in directory: URL, testFolder: String, expectedAPI: [String]
        ) async -> AcceptanceTestPreflightResult {
            await calls.preflight()
            guard mistake else { return .compiled }
            return .diagnostics([
                CompilerDiagnostic(
                    file: testFolder + "/SlotRefillTests.swift", line: 1,
                    message: "fixture compiler diagnostic", classification: .testAuthorMistake
                ),
            ], fullLog: "fixture compiler diagnostic")
        }
    }

    struct ReviewSpy: Reviewer {
        let calls: Calls
        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            await calls.review(request.round)
            return ReviewResult(passed: true, findings: [])
        }
    }

    actor Tracker: TrackerAdapter {
        private(set) var comments: [String] = []
        func pendingSignals() -> [Signal] { [] }
        func ticket(_ key: String) -> Ticket? { nil }
        func consume(_ signal: Signal, reply: String) {}
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) throws -> String {
            throw AgentFailure("GH-82 fixture must not create tickets")
        }
        func comment(on key: String, _ text: String) { comments.append(text) }
        func setStatus(of key: String, to status: String) {}
    }

    struct Artifacts: ArtifactStore {
        func put(named name: String, contents: Data) throws -> StoredArtifact {
            StoredArtifact(path: name, sha256: Hashing.sha256(contents))
        }
    }

    struct Checks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Fixture checks passed", log: "ok")
        }
    }

    struct NoExternalDependencies: ExternalDependencySource {
        func deliveredKeys() async -> Set<String> { [] }
    }
}
