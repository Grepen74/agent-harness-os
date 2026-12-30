// API: drive human tracker labels through Reconciler.runRound(waitForAgents:) with a LocalRunner.
// Read Job and JobResult events from Ledger; reopen its store and call recoverAfterRestart() to resume.
import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_292Tests {
    @Test func localClaimsCarryTheTicketFromBreakdownThroughLanding() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let ticket = await fixture.startTicket("Greeting")

        try await fixture.finish()

        let state = await fixture.ledger.workingState()
        let node = try #require(state.node(forTicket: ticket))
        try #require(node.phase == .proven)
        let log = await JobLog(fixture.ledger.allRecords())
        try log.expectResultsFromLocalRunner()
        let kinds = log.issued.map(\.job.kind)
        for kind: JobKind in [.agent(.decomposer), .agent(.testAuthor), .agent(.implementer),
                              .agent(.reviewer), .check(.leafCheck), .check(.landingCheck)] {
            #expect(kinds.contains(kind), "The ticket must go through \(kind).")
        }
        let changeReview = try #require(node.reviews.last { $0.stage == .change && $0.result.passed })
        #expect(log.accepted.contains { $0.job.run == changeReview.run && $0.job.kind == .agent(.reviewer) })
        try await fixture.expectLandings([node.id], log: log)
        #expect(await fixture.checks.completedLogs.sorted() == log.accepted.compactMap { $0.result.checkOutput?.log }.sorted(),
                "Every executed check must be accounted for in the ledger.")
    }

    @Test func restartAbandonsAnOpenAgentAndCheckThenLandsBothTicketsWithoutDuplicateResults() async throws {
        let agent = Pause()
        let check = Pause()
        let original = try Fixture(implementerPause: agent, checkPause: check)
        defer { original.removeFiles() }
        let checkingTicket = await original.startTicket("Shipping")

        let interrupted: (buildingTicket: String, log: JobLog, store: FileLedgerStore)
        defer { agent.release.open(); check.release.open() }
        do {
            try await original.drive(until: check.entered, "the first ticket's check is running")
            let buildingTicket = await original.startTicket("Greeting")
            try await original.drive(until: agent.entered, "the second ticket's implementer runs while the check is open")
            #expect(await original.workspace.mainTip == Checkout.initialMain)
            #expect(await original.workspace.publications.isEmpty)
            // Save the open-claim prefix before teardown can write graceful-stop events.
            let store = try await original.copyLedgerForRestart()
            interrupted = await (buildingTicket, JobLog(original.ledger.allRecords()), store)
        } catch {
            try await original.stop()
            throw error
        }
        try await original.stop()
        let restarted = try await original.reopen(from: interrupted.store)

        let before = await restarted.ledger.workingState()
        let building = try #require(before.node(forTicket: interrupted.buildingTicket))
        let checking = try #require(before.node(forTicket: checkingTicket))
        let buildRun = try #require(building.activeRun?.run)
        let checkRun = try #require(checking.activeRun?.run)
        let buildJob = try #require(interrupted.log.issued.first {
            $0.job.run == buildRun && $0.job.node == building.id && $0.job.kind == .agent(.implementer)
        })
        let checkJob = try #require(interrupted.log.issued.first {
            $0.job.run == checkRun && $0.job.node == checking.id && $0.job.kind == .check(.leafCheck)
        })
        for job in [buildJob, checkJob] {
            #expect(interrupted.log.results(for: job).isEmpty)
            #expect(interrupted.log.closures(for: job).isEmpty)
            #expect(interrupted.log.finishes(for: job).isEmpty)
        }

        _ = await restarted.harness.recoverAfterRestart()
        let recovered = await restarted.ledger.workingState()
        #expect(recovered.nodes[building.id]?.phase == .ready)
        #expect(recovered.nodes[building.id]?.activeRun == nil)
        #expect(recovered.nodes[checking.id]?.activeRun == nil)
        let recoveredLog = await JobLog(restarted.ledger.allRecords())
        for job in [buildJob, checkJob] { try recoveredLog.expectAbandoned(job) }

        try await restarted.finish()

        // A runner repeating a result that was already accepted before the crash gets the old receipt.
        let delivered = try #require(interrupted.log.accepted.first)
        #expect(try await restarted.ledger.acceptJobResult(delivered.result) == delivered.record.event.id)
        let finished = await restarted.ledger.workingState()
        for node in [building.id, checking.id] {
            #expect(finished.nodes[node]?.phase == .proven)
            #expect(finished.nodes[node]?.activeRun == nil)
        }
        let finalLog = await JobLog(restarted.ledger.allRecords())
        for old in [buildJob, checkJob] {
            try finalLog.expectAbandoned(old)
            #expect(finalLog.accepted.contains {
                $0.record.position > recoveredLog.lastPosition && $0.job.node == old.job.node
                    && $0.job.kind == old.job.kind && $0.job.run != old.job.run
            }, "The interrupted \(old.job.kind) must complete under a fresh run.")
        }
        try finalLog.expectResultsFromLocalRunner(except: [buildJob.job.id, checkJob.job.id])
        try await restarted.expectLandings([building.id, checking.id], log: finalLog)
        let completedChecks = await original.checks.completedLogs + restarted.checks.completedLogs
        #expect(completedChecks.sorted() == finalLog.accepted.compactMap { $0.result.checkOutput?.log }.sorted())
    }
}

private extension GH_292Tests {
    struct Fixture: Sendable {
        static let runnerID = "simulated-local-runner"
        let root: URL
        let store: FileLedgerStore
        let ledger: Ledger
        let tracker: LocalTracker
        let workspace: Checkout
        let checks: Checks
        let harness: Reconciler

        init(implementerPause: Pause? = nil, checkPause: Pause? = nil) throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "GH-292-\(UUID())")
            let store = FileLedgerStore(fileURL: root.appending(path: "ledger.jsonl"))
            let ledger = try Ledger(store: store)
            self.init(root: root, store: store, ledger: ledger, tracker: LocalTracker(store: nil),
                      workspace: Checkout(root: root, ledger: ledger), implementerPause: implementerPause,
                      checkPause: checkPause)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        private init(root: URL, store: FileLedgerStore, ledger: Ledger, tracker: LocalTracker, workspace: Checkout,
                     implementerPause: Pause? = nil, checkPause: Pause? = nil) {
            self.root = root
            self.store = store
            self.ledger = ledger
            self.tracker = tracker
            self.workspace = workspace
            let checks = Checks(ledger: ledger, workspace: workspace, pause: checkPause)
            self.checks = checks
            let roles = Roles(ledger: ledger, implementerPause: implementerPause)
            var team = AgentTeam(name: "Scripted runner workflow", decomposer: roles, testAuthor: roles, implementer: roles)
            team.reviewer = roles
            let artifacts = FileArtifactStore(directory: root.appending(path: "artifacts"))
            harness = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
                                 external: NoExternalSystem(), workspace: workspace, artifacts: artifacts,
                                 checks: checks, team: team, policy: Policy(maxParallelAgents: 2),
                                 runner: LocalRunner(id: Self.runnerID, workspace: workspace, artifacts: artifacts))
        }

        func startTicket(_ title: String) async -> String {
            let person = Participant.human("Developer")
            let ticket = await tracker.createTicket(title: title, description: "Provide the \(title.lowercased()) behavior",
                                                    acceptanceCriteria: ["The \(title.lowercased()) is available"], by: person)
            await tracker.addLabel(HarnessCommand.go.label, to: ticket.key, by: person)
            return ticket.key
        }

        func drive(until entered: TestGate, _ description: String) async throws {
            try await withHangGuard(description) {
                while !entered.isOpen {
                    try Task.checkCancellation()
                    let round = await harness.runRound(waitForAgents: false)
                    try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
                    try #require(!round.isIdle || entered.isOpen, "Went idle before \(description).")
                    await Task.yield()
                }
            }
        }

        func finish() async throws {
            try await withHangGuard("runner workflow to settle") {
                for _ in 0..<50 {
                    try Task.checkCancellation()
                    let round = await harness.runRound(waitForAgents: true)
                    try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
                    if round.isIdle { return }
                }
                Issue.record("The workflow did not settle.")
            }
        }

        func stop() async throws {
            try await withHangGuard("old runner to stop") {
                await harness.shutdown(reason: "Tear down the old side of the restart fixture")
            }
        }

        func copyLedgerForRestart() async throws -> FileLedgerStore {
            let copy = FileLedgerStore(fileURL: root.appending(path: "crash-ledger.jsonl"))
            try await ledger.exclusively { try FileManager.default.copyItem(at: store.fileURL, to: copy.fileURL) }
            return copy
        }

        func reopen(from store: FileLedgerStore) async throws -> Fixture {
            let ledger = try Ledger(store: store)
            await workspace.observe(ledger)
            return Fixture(root: root, store: store, ledger: ledger, tracker: tracker, workspace: workspace)
        }

        func expectLandings(_ nodes: Set<NodeID>, log: JobLog) async throws {
            let publications = await workspace.publications
            #expect(Set(publications.map(\.node)) == nodes)
            #expect(publications.count == nodes.count, "Only the checked landing for each node may move main.")
            for move in publications {
                let checked = log.accepted.filter {
                    $0.job.node == move.node && $0.job.kind == .check(.landingCheck)
                        && $0.job.startingCommit == move.commit && $0.result.checkOutput?.passed == true
                }
                try #require(checked.count == 1, "The new main tip must be the passing checked commit.")
                #expect(checked[0].record.position <= move.ledgerPosition, "Accept the landing result before publishing.")
                let landed = try #require(log.records.first {
                    guard $0.event.node == move.node, case .landed(let commit) = $0.event.kind else { return false }
                    return commit == move.commit
                })
                #expect(landed.position > move.ledgerPosition)
            }
            let last = try #require(publications.last)
            #expect(await workspace.mainTip == last.commit)
        }

        func removeFiles() {
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not clean up the runner fixture: \(error)") }
        }
    }

    struct Pause: Sendable {
        let entered = TestGate()
        let release = TestGate()

        func hold() async throws {
            entered.open()
            try await release.wait()
        }
    }

    struct Roles: Decomposer, TestAuthor, Implementer, Reviewer {
        static let runtime = "scripted-runtime"
        static let version = "1.27.3"
        let ledger: Ledger
        let implementerPause: Pause?

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            await recordRuntime(for: .decomposer, node: request.spec.id)
            return try await ScriptedDecomposer().proposeChildren(request)
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            await recordRuntime(for: .testAuthor, node: task.spec.id)
            return try await ScriptedTestAuthor().writeAcceptanceTests(task)
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            await recordRuntime(for: .implementer, node: task.spec.id)
            if task.spec.title == "Greeting", let implementerPause { try await implementerPause.hold() }
            return try await ScriptedImplementer().implement(task)
        }

        func review(_ request: ReviewRequest) async throws -> ReviewResult {
            await recordRuntime(for: .reviewer, node: request.spec.id)
            let passed = !request.acceptanceTests.isEmpty
                && (request.stage == .acceptanceTests || request.context.changedFiles.contains { $0.hasPrefix("Sources/") })
            return ReviewResult(passed: passed, findings: passed ? [] : ["Expected a candidate with its acceptance tests."])
        }

        private func recordRuntime(for role: AgentRole, node: NodeID) async {
            let recording = AgentRunRecording.current
            let log = await JobLog(ledger.allRecords())
            let claims = log.issued.filter { $0.job.run == recording?.runID && $0.job.node == node && $0.job.kind == .agent(role) }
            #expect(claims.count == 1, "Claim the \(role) job before invoking the agent.")
            recording?.record(runtimeResult: AgentRuntimeResult(outcome: .finished, output: "\(role) finished", usage: nil,
                                                               model: nil, effort: nil, runtimeName: Self.runtime,
                                                               runtimeVersion: Self.version))
        }
    }

    actor Checks: CheckRunner {
        static let tool = "simulated-check-tool"
        static let version = "9.2.1"
        let ledger: Ledger
        let workspace: Checkout
        private var pause: Pause?
        private(set) var completedLogs: [String] = []

        init(ledger: Ledger, workspace: Checkout, pause: Pause?) {
            self.ledger = ledger
            self.workspace = workspace
            self.pause = pause
        }

        func toolVersions(in directory: URL, log: URL?) async -> [String: String] { [Self.tool: Self.version] }

        func runChecks(in directory: URL, only target: String?) async -> CheckOutput {
            let state = await ledger.workingState()
            let node = state.nodes.values.first { workspace.worktree(for: $0.id) == directory }
            let jobs = node?.activeRun.map { state.jobExecutions(for: $0.run) } ?? []
            #expect(jobs.count == 1, "Claim the check before invoking the check tool.")
            if target != nil, let pause {
                self.pause = nil
                do { try await pause.hold() }
                catch { return CheckOutput(passed: false, summary: "interrupted", log: "\(error)") }
            }
            let hasTests = node?.recordedTests?.files.contains {
                FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
            } == true
            let hasSource = FileManager.default.fileExists(atPath: directory.appending(path: "Sources").path)
            let passed = hasTests && hasSource
            let output = CheckOutput(passed: passed, summary: passed ? "Passed" : "Missing acceptance tests or implementation",
                                     log: "Simulated check \(UUID())\n")
            completedLogs.append(output.log)
            return output
        }
    }

    actor Checkout: Workspace {
        struct Publication: Sendable {
            let node: NodeID
            let commit: String
            let ledgerPosition: Int
        }

        static let initialMain = "initial-main"
        nonisolated let root: URL
        private var ledger: Ledger
        private var heads: [URL: String] = [:]
        private var trees: [URL: [String: Data]] = [:]
        private(set) var mainTip = initialMain
        private(set) var publications: [Publication] = []

        init(root: URL, ledger: Ledger) {
            self.root = root
            self.ledger = ledger
        }

        func observe(_ ledger: Ledger) { self.ledger = ledger }
        nonisolated var testArea: String { "Tests/" }
        nonisolated var agentContext: String { "" }
        nonisolated func existingComponents() -> [String] { [] }
        nonisolated func branch(for id: NodeID) -> String { "leaf/\(id)" }
        nonisolated func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
        nonisolated func worktree(for id: NodeID) -> URL { root.appending(path: id) }

        func prepare() async throws {}
        func prepareBuild(in directory: URL) async throws {}

        func createWorktree(for id: NodeID) async throws -> URL { try makeCheckout(at: worktree(for: id)) }
        func createSnapshot() async throws -> URL? { try makeCheckout(at: root.appending(path: "snapshot-\(UUID())")) }

        private func makeCheckout(at directory: URL) throws -> URL {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            heads[directory] = mainTip
            return directory
        }

        func removeWorktree(for id: NodeID) async throws { try remove(worktree(for: id)) }

        func removeSnapshot(_ directory: URL) async {
            do { try remove(directory) }
            catch { Issue.record("Could not remove the simulated checkout: \(error)") }
        }

        private func remove(_ directory: URL) throws {
            try FileManager.default.removeItem(at: directory)
            heads[directory] = nil
            trees[directory] = nil
        }

        func head(of directory: URL) async throws -> String {
            guard let head = heads[directory] else { throw AgentFailure("No checkout at \(directory.lastPathComponent)") }
            return head
        }

        func changedFiles(in directory: URL) async throws -> [String] { trees[directory, default: [:]].keys.sorted() }

        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            let files = FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []
            var contents: [String: Data] = [:]
            for path in files where path.hasSuffix(".swift") {
                contents[path] = try Data(contentsOf: directory.appending(path: path))
            }
            guard contents != trees[directory, default: [:]] else { return nil }
            trees[directory] = contents
            let commit = UUID().uuidString
            heads[directory] = commit
            return commit
        }

        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            try await ReviewContext(baseBranch: branch, commit: head(of: directory), fullDiff: "Simulated candidate",
                                    changedFiles: changedFiles(in: directory), recentChanges: [], uiEvidence: nil)
        }

        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws { throw AgentFailure("Unexpected rework in the passing fixture.") }
        func requirementIsMerged(_ requirement: NodeIdentity) async throws -> Bool {
            publications.contains { $0.node == requirement.nodeID }
        }

        func landOnMain(_ id: NodeID) async throws -> String {
            let commit = try await head(of: worktree(for: id))
            let position = await ledger.allRecords().last?.position ?? 0
            mainTip = commit
            publications.append(Publication(node: id, commit: commit, ledgerPosition: position))
            return commit
        }
    }
}

private extension GH_292Tests {
    struct JobLog: Sendable {
        struct Issued: Sendable {
            let record: RecordedEvent
            let job: Job
            let claim: JobClaim
        }

        struct Accepted: Sendable {
            let record: RecordedEvent
            let job: Job
            let result: JobResult
        }

        let records: [RecordedEvent]
        let issued: [Issued]
        let accepted: [Accepted]
        var lastPosition: Int { records.last?.position ?? 0 }

        init(_ records: [RecordedEvent]) {
            self.records = records
            issued = records.compactMap {
                guard case .jobIssued(let job, let claim) = $0.event.kind else { return nil }
                return Issued(record: $0, job: job, claim: claim)
            }
            accepted = records.compactMap {
                guard case .jobResultAccepted(let job, let result) = $0.event.kind else { return nil }
                return Accepted(record: $0, job: job, result: result)
            }
        }

        func results(for issue: Issued) -> [Accepted] {
            accepted.filter {
                $0.job.id == issue.job.id || $0.result.jobID == issue.job.id || $0.result.claimID == issue.claim.id
            }
        }

        func closures(for issue: Issued) -> [RecordedEvent] {
            records.filter {
                guard case .jobClaimClosed(let job, let claim) = $0.event.kind else { return false }
                return job == issue.job.id && claim == issue.claim.id
            }
        }

        func finishes(for issue: Issued) -> [(position: Int, outcome: String)] {
            records.compactMap {
                guard case .runFinished(let run, let outcome) = $0.event.kind, run == issue.job.run else { return nil }
                return ($0.position, outcome)
            }
        }

        func expectAbandoned(_ issue: Issued) throws {
            let finished = finishes(for: issue)
            let closed = closures(for: issue)
            try #require(finished.count == 1 && closed.count == 1, "Finish the interrupted run and close its claim once.")
            #expect(finished[0].outcome.hasPrefix("abandoned"))
            #expect(finished[0].position > issue.record.position)
            #expect(closed[0].position > issue.record.position)
            #expect(results(for: issue).isEmpty, "An abandoned claim must not have an accepted result.")
        }

        func expectResultsFromLocalRunner(except abandoned: Set<String> = []) throws {
            let starts = records.compactMap { record -> (run: RunID, role: AgentRole, position: Int)? in
                guard case .runStarted(let run, let role) = record.event.kind else { return nil }
                return (run, role, record.position)
            }
            #expect(Set(issued.map(\.job.id)).count == issued.count)
            #expect(Set(issued.map(\.claim.id)).count == issued.count)
            #expect(issued.count == starts.count, "Each run in this passing workflow owns one job.")
            #expect(accepted.count == issued.count - abandoned.count)
            for start in starts {
                let matches = issued.filter { $0.job.run == start.run }
                try #require(matches.count == 1, "Run \(start.run) (\(start.role)) must issue exactly one job.")
                let issue = matches[0]
                #expect(issue.claim.jobID == issue.job.id)
                #expect(issue.claim.runnerID == Fixture.runnerID)
                #expect(issue.job.node != nil && issue.job.startingCommit?.isEmpty == false)
                #expect(!issue.job.requirements.isEmpty && !issue.job.policyFingerprint.isEmpty)
                if abandoned.contains(issue.job.id) { continue }
                let results = results(for: issue)
                try #require(results.count == 1, "Job \(issue.job.id) must have exactly one accepted result.")
                let delivery = results[0]
                #expect(delivery.record.position > issue.record.position)
                #expect(delivery.record.position > start.position)
                #expect(delivery.job == issue.job)
                #expect(delivery.result.jobID == issue.job.id && delivery.result.claimID == issue.claim.id)
                #expect(delivery.result.runnerID == Fixture.runnerID)
                if start.role == .verifier {
                    guard case .check = delivery.job.kind else {
                        Issue.record("Verifier run \(start.run) did not issue a check.")
                        continue
                    }
                    #expect(delivery.result.checkOutput?.passed == true)
                    #expect(delivery.result.toolVersions[Checks.tool] == Checks.version)
                } else {
                    #expect(delivery.job.kind == .agent(start.role))
                    #expect(delivery.result.runtimeVersions[Roles.runtime] == Roles.version)
                }
            }
        }
    }
}
