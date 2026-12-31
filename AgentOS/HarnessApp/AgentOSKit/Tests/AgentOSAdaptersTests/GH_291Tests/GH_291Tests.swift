// Check jobs use jobIssued(job:claim:) and jobResultAccepted(job:result:). The job carries
// its kind, checked commit and checkSuite; the result carries checkOutput and toolVersions.
// BaselineRunner.run(config:commit:repo:ledger:) uses the same ledger lifecycle.
@testable import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_291Tests {
    @Test(arguments: [true, false])
    func leafActsOnTheAcceptedResultFromItsConfiguredRunner(passed: Bool) async throws {
        let fixture = try await Fixture(leaves: [.checking], holdLanding: true)
        defer { fixture.removeFiles() }
        let leaf = try #require(fixture.leaves.first)
        let call = CheckCall(.leafCheck, fixture.workspace.worktree(for: leaf), "submitted-\(leaf)", suite: Self.suite(leaf))
        let output = CheckOutput(passed: passed, summary: "leaf verdict", log: "leaf output from configured runner\n")
        let probe = Probe(ledger: fixture.ledger, plan: [call: [output]])

        try await fixture.settle(checks: probe)

        let records = await fixture.ledger.allRecords()
        let evidence = try #require(records.first { $0.event.node == leaf && $0.evidence(commit: call.commit) != nil })
        #expect(evidence.evidence(commit: call.commit)?.passed == passed)
        Self.expectLog(fixture, node: leaf, records: records, contains: [output.log])
        let accepted = try await probe.verifyJobs()
        let result = try #require(accepted[call]?.first)
        #expect(result.position < evidence.position, "Accept the leaf job before recording its verdict.")
    }

    @Test func leafRunnerCrashIsAcceptedBeforeRetryingWithAFreshClaim() async throws {
        let fixture = try await Fixture(leaves: [.checking], holdLanding: true)
        defer { fixture.removeFiles() }
        let leaf = try #require(fixture.leaves.first)
        let call = CheckCall(.leafCheck, fixture.workspace.worktree(for: leaf), "submitted-\(leaf)", suite: Self.suite(leaf))
        let crash = CheckOutput(passed: false, summary: "runner terminated", log: "partial leaf check output\n",
                                failureKind: .runnerCrash(signal: 9))
        let retry = CheckOutput(passed: true, summary: "leaf retry passed", log: "completed leaf retry output\n")
        let probe = Probe(ledger: fixture.ledger, plan: [call: [crash, retry]])

        try await fixture.settle(checks: probe)

        let calls = await probe.calls
        try #require(calls.count == 2, "A runner crash must trigger one retry of the same check.")
        let records = await fixture.ledger.allRecords()
        let evidenceRecord = try #require(records.first { $0.event.node == leaf && $0.evidence(commit: call.commit) != nil })
        let evidence = try #require(evidenceRecord.evidence(commit: call.commit))
        #expect(evidence.passed)
        #expect(evidence.summary == retry.summary)
        #expect(await fixture.ledger.workingState().nodes[leaf]?.phase == .landing)
        Self.expectLog(fixture, node: leaf, records: records, contains: [crash.log, retry.log])

        let accepted = try await probe.verifyJobs()
        let results = try #require(accepted[call])
        try #require(results.count == 2)
        #expect(results[0].result.checkOutput?.failureKind == crash.failureKind)
        #expect(calls[1].ledgerAtStart.contains { $0.position == results[0].position },
                "Accept the crash result before acting on it by retrying.")
        #expect(results[1].position < evidenceRecord.position, "Accept the retry before recording its passing verdict.")
    }

    @Test func landingPublishesTheCheckedCommitOnlyAfterTheQuietJobIsAccepted() async throws {
        let fixture = try await Fixture(leaves: [.landing])
        defer { fixture.removeFiles() }
        let leaf = try #require(fixture.leaves.first)
        let call = CheckCall(.landingCheck, fixture.workspace.worktree(for: leaf), "rebased-\(leaf)")
        let first = Self.failure("first landing run", suites: [Self.otherSuites[0]])
        // The typed verdict, not words in stdout, makes this rerun a pass.
        let quiet = CheckOutput(passed: true, summary: "quiet verdict", log: "quiet output: previous attempt failed\n")
        let gate = CheckPause()
        let probe = Probe(ledger: fixture.ledger, plan: [call: [first, quiet]], pause: gate)
        let work = Task {
            defer { gate.started.open() }
            try await fixture.settle(checks: probe)
        }
        defer { gate.resume.open(); work.cancel() }

        try await gate.started.wait(for: "quiet landing check to stream output")
        let inFlight = await fixture.ledger.allRecords()
        Self.expectLog(fixture, node: leaf, records: inFlight, contains: [quiet.log])
        #expect(await fixture.workspace.mainTip == Fixture.base, "Main must not move while a check is still running.")
        #expect(await fixture.workspace.publications.isEmpty)
        gate.resume.open()
        try await work.value

        let publications = await fixture.workspace.publications
        let move = try #require(publications.first)
        #expect(publications.count == 1)
        #expect(move.commit == call.commit)
        #expect(await fixture.workspace.mainTip == call.commit)
        let accepted = try await probe.verifyJobs()
        let results = try #require(accepted[call])
        let decisive = try #require(results.last)
        #expect(move.ledger.contains { $0.position == decisive.position },
                "The harness must have already accepted the passing result when it moves main.")
    }

    @Test func batchDiagnosisClaimsTheFullChecksAndEverySelectedSuiteOnBothCommits() async throws {
        let fixture = try await Fixture(leaves: [.landing, .landing], isBatch: true)
        defer { fixture.removeFiles() }
        let candidate = fixture.workspace.batchDirectory
        let baseline = fixture.workspace.baselineDirectory
        let suites = Self.otherSuites
        let all = CheckCall(.landingCheck, candidate, Fixture.batch)
        let first = Self.failure("initial combined check", suites: suites)
        let quiet = Self.failure("quiet combined check", suites: suites)
        var plan = [all: [first, quiet]]
        for suite in suites {
            plan[CheckCall(.landingCheck, candidate, Fixture.batch, suite: suite)] = [
                .init(passed: true, summary: "\(suite) alone passed", log: "isolated candidate \(suite)\n")
            ]
            plan[CheckCall(.baseline, baseline, Fixture.base, suite: suite)] = [
                Self.failure("baseline test failed: \(suite)", suites: [suite])
            ]
        }
        let probe = Probe(ledger: fixture.ledger, plan: plan)

        try await fixture.settle(checks: probe)

        // The CheckRunner gave structured suite locations; its log never names those suites.
        let calls = await probe.calls
        #expect(Set(calls.filter { $0.call.directory == candidate }.compactMap(\.call.suite)) == Set(suites))
        #expect(Set(calls.filter { $0.call.directory == baseline }.compactMap(\.call.suite)) == Set(suites))
        #expect(await fixture.workspace.publications.isEmpty, "The failing checks must not publish a candidate.")
        let records = await fixture.ledger.allRecords()
        let decision = try #require(records.first { record in
            fixture.leaves.contains { $0 == record.event.node }
                && record.evidence(commit: Fixture.batch)?.failureClassification == .landingInfrastructure
        }, "The baseline failure should drive landing diagnosis, not a successful landing.")
        for member in fixture.leaves {
            Self.expectLog(fixture, node: member, records: records, contains: calls.map(\.output.log))
        }
        let accepted = try await probe.verifyJobs()
        for result in accepted.values.flatMap({ $0 }) {
            #expect(result.position < decision.position, "Accept each diagnostic check before acting on the diagnosis.")
        }
    }

    @Test func singleLeafDiagnosisAcceptsEveryCandidateAndBaselineCheckBeforeActing() async throws {
        let fixture = try await Fixture(leaves: [.landing])
        defer { fixture.removeFiles() }
        let leaf = try #require(fixture.leaves.first)
        let candidate = fixture.workspace.worktree(for: leaf)
        let commit = "rebased-\(leaf)"
        let baseline = fixture.workspace.baselineDirectory
        let suites = Self.otherSuites
        var plan: [CheckCall: [CheckOutput]] = [
            CheckCall(.landingCheck, candidate, commit): [
                Self.failure("initial single landing check", suites: suites),
                Self.failure("quiet single landing check", suites: suites)
            ],
            CheckCall(.baseline, baseline, Fixture.base): [
                Self.failure("full check without the change", suites: suites)
            ]
        ]
        for suite in suites {
            plan[CheckCall(.landingCheck, candidate, commit, suite: suite)] = [
                .init(passed: true, summary: "candidate suite passed", log: "isolated candidate \(suite)\n")
            ]
            plan[CheckCall(.baseline, baseline, Fixture.base, suite: suite)] = [
                .init(passed: true, summary: "baseline suite passed", log: "isolated baseline \(suite)\n")
            ]
        }
        let probe = Probe(ledger: fixture.ledger, plan: plan)

        try await fixture.settle(checks: probe)

        let records = await fixture.ledger.allRecords()
        let decision = try #require(records.first { $0.event.node == leaf && $0.evidence(commit: commit) != nil })
        #expect(decision.evidence(commit: commit)?.failureClassification == .unreliableTests)
        let diagnosis = try #require(records.first { record in
            guard record.event.node == leaf,
                  case .unreliableTestDiagnosed(let diagnosed, let landing) = record.event.kind else { return false }
            return Set(diagnosed) == Set(suites) && landing == commit
        }, "Use the suites reported by the runner to diagnose the failure.")
        #expect(await fixture.workspace.publications.isEmpty)
        Self.expectLog(fixture, node: leaf, records: records, contains: plan.values.flatMap { $0.map(\.log) })

        let accepted = try await probe.verifyJobs()
        for result in accepted.values.flatMap({ $0 }) {
            #expect(result.position < min(decision.position, diagnosis.position),
                    "Accept each check before recording the landing diagnosis.")
        }
    }

    @Test func finalVerificationAcceptsSeparateJobsAndReportsTheActualSwiftVersion() async throws {
        let fixture = try await Fixture(leaves: [.proven], completed: true)
        defer { fixture.removeFiles() }
        let call = CheckCall(.finalVerification, fixture.workspace.requirementDirectory, Fixture.requirementTip)
        let first = CheckOutput(passed: false, summary: "error: first final verification failed",
                                log: "first final stdout marker\nerror: first final verification failed\n")
        let quiet = CheckOutput(passed: true, summary: "swift test passed", log: "quiet final verification passed\n")
        let probe = Probe(ledger: fixture.ledger, plan: [call: [first, quiet]])
        let version = try await withHangGuard("swift --version") {
            try await ProcessRunner.run("/usr/bin/env", ["swift", "--version"], in: fixture.workspace.requirementDirectory, environmentPolicy: .harness)
        }
        try #require(version.status == 0)
        let versionLine = try #require(version.output.split(whereSeparator: \.isNewline).first.map(String.init))
        let swift = SwiftPMCheckRunner { executable, arguments, directory in
            if arguments == ["swift", "--version"] {
                return try await ProcessRunner.run(executable, arguments, in: directory, environmentPolicy: .harness)
            }
            #expect(arguments == ["swift", "test"])
            #expect(directory == call.directory)
            let output = await probe.invoke(call, log: nil)
            return ProcessRunner.Result(status: output.passed ? 0 : 1, output: output.log, crashSignal: nil,
                                        idleTimedOut: false, timedOut: false, stalledFor: nil)
        }

        try await fixture.settle(checks: swift)

        let records = await fixture.ledger.allRecords()
        let verification = try #require(records.first {
            if case .requirementVerificationFinished = $0.event.kind { return $0.event.node == Fixture.root }
            return false
        })
        let state = await fixture.ledger.workingState()
        #expect(state.nodes[Fixture.root]?.requirementVerification?.commit == call.commit)
        #expect(state.nodes[Fixture.root]?.requirementVerification?.passed == true)
        Self.expectLog(fixture, node: Fixture.root, records: records, contains: [first.log, quiet.log])
        let accepted = try await probe.verifyJobs()
        for result in try #require(accepted[call]) {
            #expect(result.position < verification.position)
            #expect(result.result.toolVersions.values.contains(versionLine),
                    "Record the first line emitted by swift --version, not a hard-coded or multiline value.")
        }
    }

    @Test func configuredMainBaselineAcceptsCommandOutputWithAnUnknownToolVersion() async throws {
        let fixture = try await Fixture(leaves: [])
        defer { fixture.removeFiles() }
        let repo = fixture.directory.appending(path: "source")
        let logLine = "configured main baseline command output \(UUID())"
        let baseline = try await withHangGuard("the configured main baseline") {
            func git(_ args: [String]) async throws -> String {
                let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + args, in: repo, environmentPolicy: .harness)
                try #require(result.status == 0, "\(result.output)")
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            _ = try await git(["init", "-q", "-b", "main"])
            try (logLine + "\n").write(to: repo.appending(path: "baseline-output.txt"), atomically: true, encoding: .utf8)
            _ = try await git(["add", "baseline-output.txt"])
            _ = try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                               "-c", "commit.gpgsign=false", "commit", "-qm", "Baseline fixture"])
            let commit = try await git(["rev-parse", "HEAD"])
            let config = RepoConfig(test: .init(command: "cat baseline-output.txt; exit 1"))
            let baseline = try await BaselineRunner(storage: fixture.directory)
                .run(config: config, commit: commit, repo: repo, ledger: fixture.ledger)
            #expect(baseline.commit == commit)
            return baseline
        }

        #expect(!baseline.passed, "Use the configured command's failing exit status.")
        let records = await fixture.ledger.allRecords()
        let issued = try #require(records.compactMap(IssuedCheck.init).first { $0.kind == .baseline })
        #expect(issued.commit == baseline.commit)
        #expect(issued.claim.jobID == issued.jobID)
        let accepted = try #require(records.compactMap(AcceptedCheck.init).first { $0.result.jobID == issued.jobID })
        #expect(accepted.position > issued.position)
        #expect(accepted.result.claimID == issued.claim.id)
        let output = try #require(accepted.result.checkOutput)
        #expect(!output.passed)
        #expect(output.log.contains(logLine))
        #expect(accepted.result.toolVersions.values.contains("unknown"))
    }

    private static let otherSuites = ["EstablishedCheckoutTests", "EstablishedShippingTests"]

    private static func suite(_ id: NodeID) -> String {
        "Suite\(id.replacingOccurrences(of: "-", with: ""))Tests"
    }

    private static func failure(_ message: String, suites: [String]) -> CheckOutput {
        .init(passed: false, summary: message, log: "runner output: \(message)\n",
              failureLocations: suites.map { CheckFailureLocation(suite: $0) })
    }

    private static func expectLog(_ fixture: Fixture, node: NodeID, records: [RecordedEvent], contains lines: [String]) {
        let logs = records.compactMap { record -> URL? in
            guard record.event.node == node, case .runStarted(let run, .verifier) = record.event.kind else { return nil }
            return fixture.artifacts.appending(path: AgentLog.fileName(node: node, run: run))
        }
        let contents = logs.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        let missing = lines.flatMap { $0.split(whereSeparator: \.isNewline) }
            .filter { line in !contents.contains { $0.contains(line) } }
        #expect(missing.isEmpty, "The live check log for \(node) must include: \(missing)")
    }
}

private struct CheckCall: Hashable, Sendable {
    let kind: JobCheckKind
    let directory: URL
    let commit: String
    let suite: String?

    init(_ kind: JobCheckKind, _ directory: URL, _ commit: String, suite: String? = nil) {
        self.kind = kind
        self.directory = directory
        self.commit = commit
        self.suite = suite
    }
}

private struct CheckPause: Sendable {
    let started = TestGate()
    let resume = TestGate()
}

private actor Probe: CheckRunner {
    struct Invocation: Sendable {
        let call: CheckCall
        let output: CheckOutput
        let ledgerAtStart: [RecordedEvent]
    }

    private let ledger: Ledger
    private let plan: [CheckCall: [CheckOutput]]
    private let pause: CheckPause?
    private(set) var calls: [Invocation] = []

    init(ledger: Ledger, plan: [CheckCall: [CheckOutput]], pause: CheckPause? = nil) {
        self.ledger = ledger
        self.plan = plan
        self.pause = pause
    }

    func runChecks(in directory: URL, only target: String?) async -> CheckOutput {
        await runChecks(in: directory, only: target, log: nil)
    }

    func runChecks(in directory: URL, only target: String?, log: URL?) async -> CheckOutput {
        guard let call = plan.keys.first(where: { $0.directory == directory && $0.suite == target }) else {
            Issue.record("Unexpected check of \(directory.lastPathComponent), suite \(target ?? "all").")
            return CheckOutput(passed: false, summary: "unexpected check", log: "")
        }
        return await invoke(call, log: log)
    }

    func invoke(_ call: CheckCall, log: URL?) async -> CheckOutput {
        let records = await ledger.allRecords()
        let occurrence = calls.count { $0.call == call }
        guard let outputs = plan[call], occurrence < outputs.count else {
            Issue.record("Unexpected repeat of \(call.commit), suite \(call.suite ?? "all").")
            return CheckOutput(passed: false, summary: "unexpected repeat", log: "")
        }
        let output = outputs[occurrence]
        calls.append(Invocation(call: call, output: output, ledgerAtStart: records))
        AgentLog.append(output.log, to: log)
        if let pause, occurrence == 1 {
            pause.started.open()
            do { try await pause.resume.wait() }
            catch {
                return CheckOutput(passed: false, summary: "check interrupted", log: "\(error)")
            }
        }
        return output
    }

    func verifyJobs() async throws -> [CheckCall: [AcceptedCheck]] {
        let records = await ledger.allRecords()
        let accepted = records.compactMap(AcceptedCheck.init)
        var byCall: [CheckCall: [AcceptedCheck]] = [:]
        var jobs: Set<String> = []
        var claims: Set<String> = []
        for (call, outputs) in plan {
            #expect(calls.count { $0.call == call } == outputs.count, "Run each configured check for \(call.commit).")
        }
        for invocation in calls {
            let call = invocation.call
            let alreadyAccepted = Set(invocation.ledgerAtStart.compactMap(AcceptedCheck.init).map(\.result.jobID))
            let issued = try #require(invocation.ledgerAtStart.compactMap(IssuedCheck.init).last {
                $0.kind == call.kind && $0.commit == call.commit && $0.suite == call.suite
                    && !alreadyAccepted.contains($0.jobID)
            }, "Issue a \(call.kind) job and claim for \(call.commit) before invoking the CheckRunner.")
            #expect(issued.claim.jobID == issued.jobID)
            #expect(jobs.insert(issued.jobID).inserted, "Each rerun needs a different job.")
            #expect(claims.insert(issued.claim.id).inserted, "Each rerun needs a different claim.")
            let matching = accepted.filter { $0.result.jobID == issued.jobID && $0.result.claimID == issued.claim.id }
            let entry = try #require(matching.first, "The harness must accept the configured CheckRunner's result.")
            #expect(matching.count == 1)
            #expect(entry.position > issued.position)
            let output = try #require(entry.result.checkOutput)
            #expect(output.passed == invocation.output.passed)
            #expect(output.summary == invocation.output.summary)
            #expect(output.log == invocation.output.log)
            #expect(output.failureLocations == invocation.output.failureLocations)
            byCall[call, default: []].append(entry)
        }
        return byCall
    }
}

private struct IssuedCheck {
    let kind: JobCheckKind
    let commit: String
    let suite: String?
    let jobID: String
    let claim: JobClaim
    let position: Int

    init?(_ record: RecordedEvent) {
        guard case .jobIssued(let job, let claim) = record.event.kind,
              case .check(let kind) = job.kind, let commit = job.startingCommit else { return nil }
        self.kind = kind
        self.commit = commit
        suite = job.checkSuite
        jobID = job.id
        self.claim = claim
        position = record.position
    }
}

private struct AcceptedCheck: Sendable {
    let result: JobResult
    let position: Int

    init?(_ record: RecordedEvent) {
        guard case .jobResultAccepted(_, let result) = record.event.kind else { return nil }
        self.result = result
        position = record.position
    }
}

private extension RecordedEvent {
    func evidence(commit: String) -> Evidence? {
        guard case .evidenceRecorded(let evidence) = event.kind, evidence.commit == commit else { return nil }
        return evidence
    }
}

private extension GH_291Tests {
    struct Fixture: Sendable {
        static let root = "wn-GH-291-root"
        static let base = "existing-branch-tip"
        static let batch = "combined-candidate-tip"
        static let requirementTip = "final-requirement-tip"

        let directory: URL
        let ledger: Ledger
        let workspace: Checkout
        let leaves: [NodeID]
        let isBatch: Bool
        var artifacts: URL { directory.appending(path: "artifacts") }

        init(leaves phases: [Phase], holdLanding: Bool = false, isBatch: Bool = false,
             completed: Bool = false) async throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH-291-\(UUID())")
            self.isBatch = isBatch
            leaves = phases.indices.map { "wn-candidate-\($0)" }
            ledger = try Ledger()
            workspace = Checkout(root: directory, ledger: ledger, holdLanding: holdLanding, supportsLandingBatches: isBatch)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for checkout in [workspace.requirementDirectory, workspace.batchDirectory, workspace.baselineDirectory] {
                try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            }
            let root = NodeSpec(id: Self.root, parent: nil, kind: .composite, title: "Requirement",
                                intent: "Check the integration", acceptanceCriteria: ["All checks pass"])
            try await ledger.append([
                LedgerEvent(node: root.id, by: .human("Developer"), kind: .nodeCreated(spec: root, ticket: "REQ")),
                LedgerEvent(node: root.id, by: .reconciler, kind: .phaseChanged(to: completed ? .proven : .split))
            ])
            for suite in GH_291Tests.otherSuites {
                let prior = NodeSpec(id: "wn-\(suite)", parent: nil, kind: .leaf, title: suite,
                                     intent: "Preserve existing behavior", acceptanceCriteria: ["Still works"])
                try await ledger.append([
                    LedgerEvent(node: prior.id, by: .human("Developer"), kind: .nodeCreated(spec: prior, ticket: prior.id)),
                    LedgerEvent(node: prior.id, by: .reconciler, kind: .testsRecorded(files: [], suite: suite)),
                    LedgerEvent(node: prior.id, by: .reconciler, kind: .phaseChanged(to: .proven)),
                    LedgerEvent(node: prior.id, by: .reconciler, kind: .requirementMerged(commit: Self.base))
                ])
            }
            for (id, phase) in zip(leaves, phases) {
                let spec = NodeSpec(id: id, parent: root.id, kind: .leaf, title: id,
                                    intent: "Verify the change", acceptanceCriteria: ["Its suite passes"], touches: [id])
                let checkout = workspace.worktree(for: id)
                let folder = workspace.testFolder(for: spec)
                for target in [checkout, workspace.batchDirectory] {
                    let tests = target.appending(path: folder)
                    try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
                    try "fixed acceptance tests for \(id)\n".write(to: tests.appending(path: "Acceptance.swift"),
                                                                   atomically: true, encoding: .utf8)
                }
                let files = ["\(folder)/Acceptance.swift"]
                let suite = GH_291Tests.suite(id)
                try await ledger.append([
                    LedgerEvent(node: id, by: .human("Developer"), kind: .nodeCreated(spec: spec, ticket: id)),
                    LedgerEvent(node: id, by: .human("Developer"), kind: .gateOpened(.build)),
                    LedgerEvent(node: id, by: .reconciler, kind: .testsRecorded(files: files, suite: suite)),
                    LedgerEvent(node: id, by: .reconciler, kind: .testsFixed(
                        digest: Hashing.digest(ofRecordedFiles: files, in: checkout))),
                    LedgerEvent(node: id, by: .agent(run: "build-\(id)", role: .implementer),
                                kind: .changeSubmitted(run: "build-\(id)", commit: "submitted-\(id)")),
                    LedgerEvent(node: id, by: .reconciler, kind: .phaseChanged(to: phase))
                ])
            }
        }

        func settle(checks: any CheckRunner) async throws {
            var policy = Policy(maxAttempts: 1, maxParallelAgents: 1)
            policy.landingBatchSize = isBatch ? 2 : 1
            let agents = NoAgents()
            let reconciler = Reconciler(
                ledger: ledger, tracker: LocalTrackerAdapter(tracker: LocalTracker(store: nil)),
                external: agents, workspace: workspace, artifacts: FileArtifactStore(directory: artifacts),
                checks: checks, team: AgentTeam(name: "GH-291", decomposer: agents, testAuthor: agents, implementer: agents),
                policy: policy
            )
            try await withHangGuard("checks to settle") {
                while true {
                    try Task.checkCancellation()
                    let report = await reconciler.runRound(waitForAgents: true)
                    try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                    if report.isIdle { return }
                }
            }
        }

        func removeFiles() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not clean up check fixtures: \(error)") }
        }
    }

    actor Checkout: Workspace {
        struct Publication: Sendable {
            let commit: String
            let ledger: [RecordedEvent]
        }

        nonisolated let root: URL
        nonisolated let supportsLandingBatches: Bool
        nonisolated var batchDirectory: URL { root.appending(path: "batch") }
        nonisolated var baselineDirectory: URL { root.appending(path: "baseline") }
        nonisolated var requirementDirectory: URL { root.appending(path: "requirement") }
        private let ledger: Ledger
        private let holdLanding: Bool
        private var rebased: Set<URL> = []
        private(set) var mainTip = Fixture.base
        private(set) var publications: [Publication] = []

        init(root: URL, ledger: Ledger, holdLanding: Bool, supportsLandingBatches: Bool) {
            self.root = root
            self.ledger = ledger
            self.holdLanding = holdLanding
            self.supportsLandingBatches = supportsLandingBatches
        }

        func createLandingBatch(for nodes: [NodeID]) async throws -> LandingBatchWorkspace {
            LandingBatchWorkspace(directory: batchDirectory, branch: "agentos/REQ", baseCommit: Fixture.base,
                                  candidateCommit: Fixture.batch, members: nodes.map {
                LandingBatchMember(node: $0, commit: "batch-member-\($0)", changedFiles: ["Sources/\($0).swift"])
            })
        }

        func landBatch(_ batch: LandingBatchWorkspace) async throws -> LandingBatchMove {
            await publish(batch.candidateCommit)
            return .landed
        }

        func landOnMain(_ id: NodeID) async throws -> String {
            let commit = try await head(of: worktree(for: id))
            await publish(commit)
            return commit
        }

        private func publish(_ commit: String) async {
            let atPublication = await ledger.allRecords()
            mainTip = commit
            publications.append(Publication(commit: commit, ledger: atPublication))
        }

        func prepare() async throws {}
        nonisolated func branch(for id: NodeID) -> String { "agentos/\(id)" }
        nonisolated func worktree(for id: NodeID) -> URL { root.appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL { throw AgentFailure("Unexpected new worktree") }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? {
            throw AgentFailure("Unexpected commit")
        }
        func head(of directory: URL) async throws -> String {
            if directory == requirementDirectory { return Fixture.requirementTip }
            if directory == batchDirectory { return Fixture.batch }
            if directory == baselineDirectory { return Fixture.base }
            return "\(rebased.contains(directory) ? "rebased" : "submitted")-\(directory.lastPathComponent)"
        }
        func changedFiles(in directory: URL) async throws -> [String] { ["Sources/\(directory.lastPathComponent).swift"] }
        nonisolated var testArea: String { "Tests/" }
        nonisolated func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.testTarget)" }
        nonisolated var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult {
            rebased.insert(directory)
            return .clean
        }
        func abortRebase(_ directory: URL) async throws {}
        func resetForRework(_ directory: URL) async throws {}
        func whyLandingMustWait(for id: NodeID) async throws -> String? {
            holdLanding ? "Another checkout holds the shared branch" : nil
        }
        nonisolated func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws {}
        func createSnapshot(for id: NodeID) async throws -> URL? { baselineDirectory }
        func requirementWorktree(for requirement: NodeIdentity) async throws -> URL { requirementDirectory }
        func requirementIsMerged(_ requirement: NodeIdentity) async throws -> Bool { publications.count > 0 }
    }

    struct NoAgents: Decomposer, TestAuthor, Implementer, ExternalDependencySource {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("Unexpected decomposition")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("Unexpected test author")
        }
        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("Unexpected implementer")
        }
        func deliveredKeys() async -> Set<String> { [] }
    }
}
