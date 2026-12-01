// API: Policy.pipeline = .singleOwner selects owner runs from AgentTeam.owner (Owner.own(_:)).
// Rework is observable in AgentTask.previousFailure and the leaf's ledger, including testsFixed.
// Criterion 4 (single-owner pipeline in docs/real-repo-mode.md) is verified by reviewing the diff.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_187Tests {
    @Test(arguments: [
        Scenario.compilePreflight, .acceptanceReview, .ownSuite, .changeReview,
    ])
    fileprivate func failuresStartANewOwnerRunWithFeedback(_ scenario: Scenario) async throws {
        let fixture = try await Fixture(scenario)
        defer { fixture.cleanUp() }
        let records = try await fixture.settle()

        let rerun = try await fixture.requireRework(records, carrying: scenario.feedback)
        #expect(await fixture.agents.ownerTasks.first?.previousFailure == nil)
        #expect(rerun.spec.id == Fixture.spec.id)
    }

    @Test func ordinaryReworkCannotEditTheReviewedAcceptanceTests() async throws {
        let fixture = try await Fixture(.lockedEdit)
        defer { fixture.cleanUp() }
        let records = try await fixture.settle()

        let rerun = try await fixture.requireRework(records, carrying: Scenario.lockedEdit.feedback)
        let lock = try #require(records.firstIndex { if case .testsFixed = $0.event.kind { true } else { false } })
        let passed = try #require(Self.acceptancePasses(in: records).first)
        let started = try #require(Self.start(of: rerun.run, in: records))
        #expect(passed < lock && lock < started)

        let message = "Acceptance tests were changed after they were fixed (not allowed)"
        #expect(records.dropFirst(started + 1).contains {
            switch $0.event.kind {
            case .evidenceRecorded(let evidence):
                return evidence.builtBy == rerun.run && !evidence.passed && evidence.summary == message
            case .attemptFailed(let summary):
                return summary == message
            default:
                return false
            }
        }, "The owner changed a locked test; verification must reject that candidate.")
        #expect(!(await fixture.trace.steps).contains(.landed))
    }

    @Test(arguments: [Scenario.testFinding, .brokenReport])
    fileprivate func returningAnOwnTestLetsTheOwnerReviseItAndRequiresFreshApproval(_ scenario: Scenario) async throws {
        let fixture = try await Fixture(scenario)
        defer { fixture.cleanUp() }
        let records = try await fixture.settle()

        let repair = try await fixture.requireRework(records, carrying: scenario.feedback)
        let started = try #require(Self.start(of: repair.run, in: records))
        let passes = Self.acceptancePasses(in: records)
        let originalPass = try #require(passes.first { $0 < started })
        let repairedPass = try #require(passes.first { $0 > started })
        let locks = records.enumerated().compactMap { index, record -> (Int, String)? in
            guard case .testsFixed(let digest) = record.event.kind else { return nil }
            return (index, digest)
        }
        let originalLock = try #require(locks.first { originalPass < $0.0 && $0.0 < started })
        let repairedLock = try #require(locks.last { $0.0 > repairedPass })
        #expect(repairedLock.1 != originalLock.1, "The new lock must describe the revised test, not the original.")
        let node = try #require(await fixture.ledger.workingState().nodes[Fixture.spec.id])
        #expect(node.testsDigest == repairedLock.1)
        #expect(node.phase == .proven, "The repaired, re-reviewed candidate should be able to land.")

        let steps = await fixture.trace.steps
        let revisedTest = Fixture.tests(scenario == .brokenReport ? 3 : 2)
        let preflight = try #require(steps.firstIndex(of: .compile(revisedTest)))
        let review = try #require(steps.firstIndex(of: .review(.acceptanceTests, revisedTest)))
        let check = try #require(steps.firstIndex(of: .ownSuite(revisedTest, lock: repairedLock.1)),
                                 "The corrected test must already be locked when its suite runs.")
        let changeReview = try #require(steps.firstIndex(of: .review(.change, revisedTest)))
        let landed = try #require(steps.firstIndex(of: .landed))
        #expect(preflight < review && review < check && check < changeReview && changeReview < landed)
    }

    private static func acceptancePasses(in records: [RecordedEvent]) -> [Int] {
        records.indices.filter {
            guard case .reviewRecorded(let review) = records[$0].event.kind else { return false }
            return review.stage == .acceptanceTests && review.result.passed
        }
    }

    private static func start(of run: RunID, in records: [RecordedEvent]) -> Int? {
        records.firstIndex {
            guard case .runStarted(let id, _) = $0.event.kind else { return false }
            return id == run
        }
    }
}

private extension GH_187Tests {
    enum Scenario: Sendable {
        case compilePreflight, acceptanceReview, ownSuite, changeReview, lockedEdit, testFinding, brokenReport

        var feedback: String {
            switch self {
            case .compilePreflight: "Use the declared sampleCount signature."
            case .acceptanceReview: "Exercise the public entry point."
            case .ownSuite: "sampleCount omitted the first sample."
            case .changeReview, .lockedEdit: "Handle a count of zero in the implementation."
            case .testFinding: "The test asserts the wrong count."
            case .brokenReport: "The locked test counts samples that were filtered out."
            }
        }
    }

    enum Step: Equatable {
        case compile(String?), review(ReviewStage, String?), ownSuite(String?, lock: String?), landed
    }

    actor Trace {
        private(set) var steps: [Step] = []
        func record(_ step: Step) { steps.append(step) }
    }

    struct Fixture: Sendable {
        static let spec = NodeSpec(id: "wn-Owner-1", parent: nil, kind: .leaf, title: "Count samples",
                                   intent: "Count usable samples", acceptanceCriteria: ["Report the usable count"],
                                   touches: ["Sources"])
        static let testArea = "Tests/AgentOSAdaptersTests/"
        static let testFolder = testArea + spec.testTarget
        static let testFile = testFolder + "/\(spec.testTarget).swift"
        static let sourceFile = "Sources/SampleCount/Count.swift"

        let root: URL
        let ledger: Ledger
        let trace = Trace()
        let agents: Agents
        let reconciler: Reconciler

        init(_ scenario: Scenario) async throws {
            let package = URL(filePath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            root = package.appending(path: ".build/GH187-fixtures/\(UUID().uuidString)")
            let tracker = LocalTracker(project: "Owner", store: nil)
            let person = Participant.human("Alice")
            let ticket = await tracker.createTicket(title: Self.spec.title, description: Self.spec.intent,
                                                    acceptanceCriteria: Self.spec.acceptanceCriteria, by: person)
            ledger = try Ledger()
            try await ledger.append([
                LedgerEvent(node: Self.spec.id, by: person, kind: .nodeCreated(spec: Self.spec, ticket: ticket.key)),
                LedgerEvent(node: Self.spec.id, by: person, kind: .gateOpened(.build)),
            ])
            agents = Agents(scenario)
            let services = Services(scenario: scenario, trace: trace, ledger: ledger)
            let workspace = Checkout(directory: root.appending(path: "worktree"), trace: trace)
            var team = AgentTeam(name: "sample count", decomposer: services, testAuthor: agents, implementer: agents)
            team.owner = agents
            team.reviewer = services
            var policy = Policy(guesswork: .autonomous)
            policy.pipeline = .singleOwner
            reconciler = Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: services,
                workspace: workspace, artifacts: FileArtifactStore(directory: root.appending(path: "artifacts")),
                checks: services, team: team, policy: policy, acceptanceTestPreflight: services)
        }

        func settle() async throws -> [RecordedEvent] {
            try await withHangGuard("GH-187 pipeline reaches a settled state") {
                for _ in 0..<50 {
                    let round = await reconciler.runRound(waitForAgents: true)
                    try #require(round.safeStop == nil, "Reconciler stopped early: \(round.safeStop ?? "")")
                    if round.isIdle { return await ledger.records(for: Self.spec.id) }
                }
                Issue.record("The fixture did not settle.")
                return await ledger.records(for: Self.spec.id)
            }
        }

        func requireRework(_ records: [RecordedEvent], carrying feedback: String) async throws -> AgentTask {
            let starts = records.compactMap { record -> (RunID, AgentRole)? in
                guard case .runStarted(let id, let role) = record.event.kind else { return nil }
                return (id, role)
            }
            #expect(!starts.contains { $0.1 == .testAuthor || $0.1 == .implementer },
                    "Single-owner work must not start a relay worker.")
            let tasks = await agents.ownerTasks
            let rework = try #require(tasks.dropFirst().first { $0.previousFailure?.contains(feedback) == true },
                                      "A new owner task must receive this previous failure: \(feedback)")
            #expect(rework.run != tasks.first?.run)
            #expect(starts.contains { $0.0 == rework.run && $0.1.rawValue == "owner" })
            return rework
        }

        func cleanUp() {
            guard FileManager.default.fileExists(atPath: root.path) else { return }
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove the GH-187 fixture: \(error)") }
        }

        static func tests(_ count: Int) -> String {
            """
            import Testing
            @testable import SampleCount
            @Suite struct \(spec.testTarget) {
                @Test func reportsCount() { #expect(sampleCount() == \(count)) }
            }

            """
        }

        static func source(revision: Int, count: Int = 1) -> String {
            "func sampleCount() -> Int { \(count) } // revision \(revision)\n"
        }

        static func write(_ content: String, to path: String, in directory: URL) throws {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file, atomically: true, encoding: .utf8)
        }

        static func read(_ path: String, in directory: URL) throws -> String? {
            let file = directory.appending(path: path)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            return try String(contentsOf: file, encoding: .utf8)
        }
    }

    actor Agents: Owner, TestAuthor, Implementer {
        let scenario: Scenario
        private(set) var ownerTasks: [AgentTask] = []

        init(_ scenario: Scenario) { self.scenario = scenario }

        func own(_ task: AgentTask) async throws -> AgentReport {
            ownerTasks.append(task)
            let run = ownerTasks.count
            if scenario == .brokenReport, run == 2 {
                return AgentReport(brokenTest: BrokenTestReport(
                    testName: "\(Fixture.spec.testTarget).reportsCount", reason: scenario.feedback))
            }
            if scenario == .lockedEdit, run > 2 {
                return AgentReport(questions: [AgentQuestion(question: "How should the rejected edit be handled?")])
            }
            switch scenario {
            case .compilePreflight, .acceptanceReview, .testFinding, .brokenReport, .lockedEdit:
                try Fixture.write(Fixture.tests(run), to: Fixture.testFile, in: task.directory)
            default:
                if run == 1 { try Fixture.write(Fixture.tests(1), to: Fixture.testFile, in: task.directory) }
            }
            let revisesTests = [.compilePreflight, .acceptanceReview, .testFinding, .brokenReport, .lockedEdit].contains(scenario)
            let count = scenario == .ownSuite && run == 1 ? 0 : (revisesTests ? run : 1)
            try Fixture.write(Fixture.source(revision: run, count: count), to: Fixture.sourceFile, in: task.directory)
            return AgentReport()
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            try Fixture.write(Fixture.tests(1), to: Fixture.testFile, in: task.directory)
            return AgentReport()
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            try Fixture.write(Fixture.source(revision: 1), to: Fixture.sourceFile, in: task.directory)
            return AgentReport()
        }
    }

    struct Services: AcceptanceTestPreflight, Reviewer, CheckRunner, Decomposer, ExternalDependencySource {
        let scenario: Scenario
        let trace: Trace
        let ledger: Ledger

        func compileTests(in directory: URL, testFolder: String, expectedAPI: [String]) async -> AcceptanceTestPreflightResult {
            do {
                let tests = try Fixture.read(Fixture.testFile, in: directory)
                await trace.record(.compile(tests))
                if scenario == .compilePreflight, tests == Fixture.tests(1) {
                    return .diagnostics([CompilerDiagnostic(file: Fixture.testFile, line: 4, message: scenario.feedback,
                                                           classification: .testAuthorMistake)], fullLog: scenario.feedback)
                }
                return .compiled
            } catch {
                Issue.record("The compile fixture could not read its test: \(error)")
                return .skipped
            }
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            let tests = request.acceptanceTests[Fixture.testFile]
            await trace.record(.review(request.stage, tests))
            if request.stage == .acceptanceTests, scenario == .acceptanceReview, tests == Fixture.tests(1) {
                return ReviewResult(passed: false, findings: [scenario.feedback])
            }
            if request.stage == .change, request.context.fullDiff.contains(Fixture.source(revision: 1)) {
                switch scenario {
                case .changeReview, .lockedEdit:
                    return ReviewResult(passed: false, findings: [scenario.feedback])
                case .brokenReport:
                    return ReviewResult(passed: false, findings: ["Look into why sampleCount disagrees with the test."])
                case .testFinding:
                    return ReviewResult(passed: false, findings: [], testFindings: [scenario.feedback])
                default: break
                }
            }
            return ReviewResult(passed: true, findings: [])
        }

        func runChecks(in directory: URL, only suite: String?) async -> CheckOutput {
            do {
                if suite == Fixture.spec.testTarget {
                    let tests = try Fixture.read(Fixture.testFile, in: directory)
                    let lock = await ledger.workingState().nodes[Fixture.spec.id]?.testsDigest
                    await trace.record(.ownSuite(tests, lock: lock))
                    if scenario == .ownSuite,
                       try Fixture.read(Fixture.sourceFile, in: directory) == Fixture.source(revision: 1, count: 0) {
                        return CheckOutput(passed: false, summary: scenario.feedback, log: scenario.feedback,
                                           failingTargets: [Fixture.spec.testTarget])
                    }
                }
                return CheckOutput(passed: true, summary: "Passed", log: "Test run with 1 test passed")
            } catch {
                Issue.record("The check fixture could not read its candidate: \(error)")
                return CheckOutput(passed: false, summary: "\(error)", log: "\(error)")
            }
        }

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("The fixture is a leaf.")
        }
        func deliveredKeys() async -> Set<String> { [] }
    }

    /// Two tracked files and an empty landing base; no real repository or subprocesses.
    actor Checkout: Workspace {
        nonisolated let directory: URL
        let trace: Trace
        private var committed: [String: String] = [:]
        private var keptImplementation: String?
        private var revision = 0

        init(directory: URL, trace: Trace) {
            self.directory = directory
            self.trace = trace
        }

        nonisolated var testArea: String { Fixture.testArea }
        nonisolated var agentContext: String { "" }
        nonisolated func branch(for id: NodeID) -> String { "agentos/\(id)" }
        nonisolated func worktree(for id: NodeID) -> URL { directory }
        nonisolated func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
        nonisolated func existingComponents() -> [String] { ["Sources"] }
        func prepare() async throws {}
        func createWorktree(for id: NodeID) async throws -> URL {
            try await createWorktree(for: id, keeping: [])
        }
        func createWorktree(for id: NodeID, keeping paths: [String]) async throws -> URL {
            committed = committed.filter { file, _ in Self.matches(file, paths) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try syncCheckout(except: [])
            return directory
        }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            var current: [String: String] = [:]
            for path in [Fixture.testFile, Fixture.sourceFile] {
                current[path] = try Fixture.read(path, in: directory)
            }
            guard current != committed else { return nil }
            committed = current
            revision += 1
            return "commit-\(revision)"
        }
        func head(of directory: URL) async throws -> String { "commit-\(revision)" }
        func changedFiles(in directory: URL) async throws -> [String] { committed.keys.sorted() }
        func discardChanges(keeping paths: [String], in directory: URL) async throws {
            try syncCheckout(except: paths)
        }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            ReviewContext(baseBranch: branch, commit: "commit-\(revision)",
                          fullDiff: committed.values.sorted().joined(separator: "\n"), changedFiles: committed.keys.sorted(),
                          recentChanges: [], uiEvidence: nil)
        }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {
            committed.removeValue(forKey: Fixture.sourceFile)
            revision += 1
            try syncCheckout(except: [])
        }
        func keepImplementation(_ directory: URL, for id: NodeID) async throws -> [String] {
            keptImplementation = try Fixture.read(Fixture.sourceFile, in: directory)
            return keptImplementation == nil ? [] : [Fixture.sourceFile]
        }
        func restoreUnfinishedWork(for id: NodeID, in directory: URL) async throws -> [String] {
            guard let keptImplementation else { return [] }
            try Fixture.write(keptImplementation, to: Fixture.sourceFile, in: directory)
            return [Fixture.sourceFile]
        }
        func forgetUnfinishedWork(for id: NodeID) async throws { keptImplementation = nil }
        func landOnMain(_ id: NodeID) async throws -> String {
            await trace.record(.landed)
            return "commit-\(revision)"
        }
        func prepareBuild(in directory: URL) async throws {}

        private func syncCheckout(except paths: [String]) throws {
            for path in [Fixture.testFile, Fixture.sourceFile] where !Self.matches(path, paths) {
                if let content = committed[path] {
                    try Fixture.write(content, to: path, in: directory)
                } else if try Fixture.read(path, in: directory) != nil {
                    try FileManager.default.removeItem(at: directory.appending(path: path))
                }
            }
        }

        private static func matches(_ file: String, _ paths: [String]) -> Bool {
            paths.contains { file == $0 || file.hasPrefix($0 + "/") }
        }
    }
}
