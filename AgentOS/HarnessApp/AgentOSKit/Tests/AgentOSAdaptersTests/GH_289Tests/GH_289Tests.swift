// API: Core's Codable Job, JobClaim and JobResult carry a contract version. Ledger.issueJob,
// closeJobClaim and acceptJobResult own intake; refusals use LedgerError.notAllowed and the
// acknowledgement is the accepted event's UUID. WorkingState.jobExecutions(for:) exposes the
// job, claim and optional result. LedgerPane renders .jobIssued and .jobResultAccepted.
// Diff review only (criterion 6): real-repo-mode.md explains jobs, claims, results and runner metadata.
import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_289Tests {
    @Test(arguments: AgentRole.allCases.map { JobKind.agent($0) } + [
        .check(.leafCheck), .check(.baseline), .check(.landingCheck), .check(.finalVerification),
    ])
    func jobClaimAndResultKeepTheirPayloadsThroughJSON(kind: JobKind) throws {
        let fixture = Fixture(kind: kind)
        let job = try Self.roundTrip(fixture.job)
        #expect(job.contractVersion == fixture.version)
        #expect(job.id == "job-maple")
        #expect(job.node == "wn-maple")
        #expect(job.run == "run-maple")
        #expect(job.kind == kind)
        #expect(job.startingCommit == Fixture.startingCommit)
        #expect(job.requirements == ["os": "macOS", "swift": "6.2"])
        #expect(job.policyFingerprint == "policy-maple")

        let claim = try Self.roundTrip(fixture.claim)
        #expect(claim.contractVersion == fixture.version)
        #expect(claim.id == "claim-cedar")
        #expect(claim.jobID == job.id)
        #expect(claim.runnerID == "Cedar Mac")

        let result = try Self.roundTrip(fixture.result())
        #expect(result.contractVersion == fixture.version)
        #expect(result.jobID == job.id)
        #expect(result.claimID == claim.id)
        #expect(result.runnerID == claim.runnerID)
        #expect(result.outcome == "failed")
        #expect(result.output == "Compiling Maple\nOne test failed\n")
        #expect(result.commitReferences == [
            "ce2d7f36fe2a3f6ea7182b3bb5d4a2a9618dcf76", "c01c097562492132b327711871baa657d4d678bd",
        ])
        #expect(result.evidenceFiles == [
            StoredArtifact(path: "evidence/check.log", sha256: Fixture.logChecksum),
            StoredArtifact(path: "evidence/summary.json", sha256: Fixture.summaryChecksum),
        ])
        #expect(result.toolVersions == ["Swift": "6.8.4", "git": "2.49.3"])
        #expect(result.runtimeVersions == ["Copilot": "2.7.3"])
    }

    @Test
    func unsupportedResultVersionNamesBothVersionsAndWritesNothing() async throws {
        let fixture = Fixture()
        let ledger = try await Self.ledgerWithNode()
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let unsupported = fixture.version + 913
        let incoming = try Self.roundTrip(fixture.result(version: unsupported))

        let reason = try await Self.refusal(for: incoming, in: ledger)
        let numbers = reason.split(whereSeparator: { !$0.isNumber }).map(String.init)
        #expect(reason.localizedCaseInsensitiveContains("version"))
        #expect(numbers.contains(String(unsupported)), "Expected the received version in: \(reason)")
        #expect(numbers.contains(String(fixture.version)), "Expected the supported version in: \(reason)")
    }

    @Test
    func issuanceWritesOneEventWithTheJobAndItsExclusiveClaim() async throws {
        let fixture = Fixture()
        let ledger = try await Self.ledgerWithNode()
        let before = await ledger.allRecords().count
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let issued = await ledger.allRecords().dropFirst(before)
        try #require(issued.count == 1, "The job and the claim must be recorded together.")
        let event = try #require(issued.first?.event)
        #expect(event.node == fixture.job.node)
        guard case .jobIssued(let job, let claim) = event.kind else {
            Issue.record("Expected an issued-job event, got \(event.kind.summary)")
            return
        }
        #expect(job == fixture.job)
        #expect(claim == fixture.claim)
    }

    @Test
    func anotherRunnerCannotClaimAnAlreadyClaimedJob() async throws {
        let fixture = Fixture()
        let ledger = try await Self.ledgerWithNode()
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let before = await ledger.allRecords().map(\.hash)
        let second = JobClaim(contractVersion: fixture.version, id: "claim-birch",
                              jobID: fixture.job.id, runnerID: "Birch Mac")

        await #expect(throws: LedgerError.self) {
            try await ledger.issueJob(fixture.job, claim: second)
        }
        #expect(await ledger.allRecords().map(\.hash) == before)
    }

    @Test
    func aMatchingResultIsRecordedOnceWithObservedRunnerMetadata() async throws {
        let fixture = Fixture()
        let ledger = try await Self.ledgerWithNode()
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let before = await ledger.allRecords().count
        let submitted = fixture.result()
        let acknowledgement = try await ledger.acceptJobResult(submitted)

        let appended = await ledger.allRecords().dropFirst(before)
        try #require(appended.count == 1, "Intake must record exactly one accepted-result event.")
        let event = try #require(appended.first?.event)
        guard case .jobResultAccepted(let job, let result) = event.kind else {
            Issue.record("Expected an accepted-result event, got \(event.kind.summary)")
            return
        }
        #expect(event.id == acknowledgement)
        #expect(job == fixture.job)
        #expect(result == submitted, "The ledger must record the actual runner, tool and runtime versions.")
    }

    enum Unmatched: CaseIterable {
        case unknownJob, wrongClaim, wrongRunner, closedClaim, wrongClaimAfterAcceptance, wrongRunnerAfterAcceptance
    }

    @Test(arguments: Unmatched.allCases)
    func anUnmatchedResultExplainsWhichCheckFailedWithoutWriting(scenario: Unmatched) async throws {
        let fixture = Fixture()
        let store = InMemoryLedgerStore()
        let ledger = try await Self.ledgerWithNode(store: store)
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let (submitted, diagnosticPhrases): (JobResult, [String])
        switch scenario {
        case .unknownJob:
            (submitted, diagnosticPhrases) = (fixture.result(jobID: "job-sequoia"),
                                              ["unknown", "not found", "no such job", "no job", "not issued"])
        case .wrongClaim, .wrongClaimAfterAcceptance:
            (submitted, diagnosticPhrases) = (fixture.result(claimID: "claim-unknown"),
                                              ["claim id", "claim mismatch", "claim does not match", "wrong claim",
                                               "claim-unknown"])
        case .wrongRunner, .wrongRunnerAfterAcceptance:
            (submitted, diagnosticPhrases) = (fixture.result(runnerID: "Birch Mac"),
                                              ["runner id", "runner mismatch", "runner does not match", "wrong runner",
                                               "birch mac"])
        case .closedClaim:
            try await ledger.closeJobClaim(jobID: fixture.job.id, claimID: fixture.claim.id)
            (submitted, diagnosticPhrases) = (fixture.result(), ["closed", "abandoned", "no open claim"])
        }
        if scenario == .wrongClaimAfterAcceptance || scenario == .wrongRunnerAfterAcceptance {
            _ = try await ledger.acceptJobResult(fixture.result())
        }

        let ledgers = scenario == .closedClaim ? [ledger, try Ledger(store: store)] : [ledger]
        for intake in ledgers {
            let reason = try await Self.refusal(for: submitted, in: intake)
            if scenario == .unknownJob {
                #expect(reason.localizedCaseInsensitiveContains("job"))
            }
            #expect(diagnosticPhrases.contains { reason.localizedCaseInsensitiveContains($0) },
                    "Expected a diagnostic for \(scenario), got: \(reason)")
        }
    }

    @Test
    func aRetransmissionReturnsTheOriginalAcknowledgementWithoutAnAppend() async throws {
        let fixture = Fixture()
        let store = InMemoryLedgerStore()
        let ledger = try await Self.ledgerWithNode(store: store)
        try await ledger.issueJob(fixture.job, claim: fixture.claim)
        let result = fixture.result()
        let original = try await ledger.acceptJobResult(result)
        let afterIntake = store.loadAll().map(\.hash)
        let retransmission = try Self.roundTrip(result)

        #expect(try await ledger.acceptJobResult(retransmission) == original)
        #expect(store.loadAll().map(\.hash) == afterIntake)

        let reopened = try Ledger(store: store)
        #expect(try await reopened.acceptJobResult(retransmission) == original)
        #expect(store.loadAll().map(\.hash) == afterIntake)
    }

    @Test
    func eachRunsJobAndClaimReplayWithOnlyTheVersionsActuallyReported() async throws {
        let fixture = Fixture()
        let pending = Fixture(id: "job-oak", run: "run-oak", claimID: "claim-oak", runnerID: "Oak Mac")
        try await Self.withFileStore { store in
            let ledger = try await Self.ledgerWithNode(store: store)
            try await ledger.issueJob(fixture.job, claim: fixture.claim)
            try await ledger.issueJob(pending.job, claim: pending.claim)
            let result = fixture.result()
            _ = try await ledger.acceptJobResult(result)
            let reopened = try Ledger(store: store)
            let chain = await reopened.verifyChain()
            #expect(chain.isIntact, "\(chain.problem?.reason ?? "")")
            for state in [await ledger.workingState(), await reopened.workingState()] {
                Self.expectExecution(in: state, for: fixture, result: result)
                Self.expectExecution(in: state, for: pending, result: nil)
            }
        }
    }

    @Test
    func aPreJobLedgerVerifiesAndReplaysItsOriginalRunsWithoutJobMetadata() async throws {
        try await Self.withFileStore { store in
            try Self.legacyLedger.write(to: store.fileURL, atomically: true, encoding: .utf8)
            let ledger = try Ledger(store: store)
            let chain = await ledger.verifyChain()
            #expect(chain.isIntact, "\(chain.problem?.reason ?? "")")
            #expect(chain.checked == 8)

            let state = await ledger.workingState()
            let leaf = try #require(state.nodes["old-leaf"])
            #expect(leaf.phase == .building)
            #expect(leaf.testsDigest == "legacy-tests")
            #expect(leaf.activeRun?.run == "old-active")
            #expect(leaf.activeRun?.role == .implementer)
            #expect(state.nodes["old-parent"]?.gates.contains(.build) == true)
            #expect(state.jobExecutions(for: "old-active").isEmpty)
            #expect(state.jobExecutions(for: "old-finished").isEmpty)
        }
    }

    @Test(arguments: [JobKind.agent(.testAuthor), .check(.landingCheck)]) @MainActor
    func ledgerPaneShowsTheIssuedJobAndTheAcceptedResultInTheirOwnRows(kind: JobKind) async throws {
        let fixture = Fixture(kind: kind)
        let issuedEvent = EventKind.jobIssued(job: fixture.job, claim: fixture.claim)
        let acceptedEvent = EventKind.jobResultAccepted(job: fixture.job, result: fixture.result())
        let ledger = try Self.ledgerForDisplay([
            issuedEvent, acceptedEvent, .runFinished(run: "legacy-run", outcome: "finished with a note"),
        ], node: fixture.job.node)
        let control = try await Self.paneText(ledger, kind: .runFinished)
        try #require(RenderedUI.shows("finished with a note", in: control), "Could not read an existing ledger row: \(control)")

        let kindText = kind == .agent(.testAuthor) ? AgentRole.testAuthor.title : "landing check"
        let startingCommit = try #require(fixture.job.startingCommit)
        let common = [fixture.job.id, fixture.job.run, kindText, fixture.claim.runnerID,
                      String(startingCommit.prefix(8))]
        let issued = try await Self.paneText(ledger, kind: LedgerEventKind(issuedEvent))
        let accepted = try await Self.paneText(ledger, kind: LedgerEventKind(acceptedEvent))

        for field in common + ["issued"] {
            #expect(RenderedUI.shows(field, in: issued), "Issued row is missing '\(field)': \(issued)")
        }
        for field in common + ["accepted", "Swift", "6.8.4", "git", "2.49.3", "Copilot", "2.7.3"] {
            #expect(RenderedUI.shows(field, in: accepted), "Accepted row is missing '\(field)': \(accepted)")
        }
        #expect(!RenderedUI.shows(startingCommit, in: issued))
        #expect(!RenderedUI.shows(startingCommit, in: accepted))
    }
}

private extension GH_289Tests {
    struct Fixture {
        static let startingCommit = "ace342fd8842c2a33714f2092d82f522317d6b94"
        static let logChecksum = "fc744baa85ca82ce2971a3258f66e1307b3f8f7f3dfe55e480ef2eb75611579f"
        static let summaryChecksum = "e1d19bd37c3797651a78276cd688ee3648e5892c8f02af2ac5b8433064d5376c"
        let version = JobResult.currentContractVersion
        let job: Job
        let claim: JobClaim

        init(kind: JobKind = .check(.leafCheck), id: String = "job-maple", run: RunID = "run-maple",
             claimID: String = "claim-cedar", runnerID: String = "Cedar Mac") {
            job = Job(contractVersion: version, id: id, node: "wn-maple", run: run, kind: kind,
                      startingCommit: Self.startingCommit, requirements: ["os": "macOS", "swift": "6.2"],
                      policyFingerprint: "policy-maple")
            claim = JobClaim(contractVersion: version, id: claimID, jobID: id, runnerID: runnerID)
        }

        func result(version: Int? = nil, jobID: String? = nil, claimID: String? = nil,
                    runnerID: String? = nil) -> JobResult {
            JobResult(contractVersion: version ?? self.version, jobID: jobID ?? job.id,
                      claimID: claimID ?? claim.id, runnerID: runnerID ?? claim.runnerID,
                      outcome: "failed", output: "Compiling Maple\nOne test failed\n",
                      commitReferences: ["ce2d7f36fe2a3f6ea7182b3bb5d4a2a9618dcf76", "c01c097562492132b327711871baa657d4d678bd"],
                      evidenceFiles: [StoredArtifact(path: "evidence/check.log", sha256: Self.logChecksum),
                                      StoredArtifact(path: "evidence/summary.json", sha256: Self.summaryChecksum)],
                      toolVersions: ["Swift": "6.8.4", "git": "2.49.3"], runtimeVersions: ["Copilot": "2.7.3"])
        }
    }

    static func ledgerWithNode(store: any LedgerStore = InMemoryLedgerStore()) async throws -> Ledger {
        let ledger = try Ledger(store: store)
        let spec = NodeSpec(id: "wn-maple", kind: .leaf, title: "Maple", intent: "Check the Maple change",
                        acceptanceCriteria: ["Maple checks pass"])
        try await ledger.append([LedgerEvent(node: spec.id, by: .reconciler,
                                         kind: .nodeCreated(spec: spec, ticket: "MAPLE"))])
        return ledger
    }

    static func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        let encoder = JSONEncoder()
        let data = try encoder.encode(value)
        let decoded = try JSONDecoder().decode(Value.self, from: data)
        let original = try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let reencoded = try #require(JSONSerialization.jsonObject(with: encoder.encode(decoded)) as? NSDictionary)
        #expect(original == reencoded, "Round-tripping \(Value.self) changed its JSON payload.")
        return decoded
    }

    static func refusal(for result: JobResult, in ledger: Ledger) async throws -> String {
        let before = await ledger.allRecords().map(\.hash)
        var reason: String?
        do {
            _ = try await ledger.acceptJobResult(result)
        } catch LedgerError.notAllowed(let refusal) {
            reason = refusal
        }
        #expect(await ledger.allRecords().map(\.hash) == before, "A refused result must not write anything.")
        return try #require(reason, "Expected the ledger to refuse the result with a reason.")
    }

    static func expectExecution(in state: WorkingState, for fixture: Fixture, result: JobResult?) {
        let executions = state.jobExecutions(for: fixture.job.run)
        #expect(executions.map(\.job) == [fixture.job], "The run must expose its own issued job.")
        #expect(executions.map(\.claim) == [fixture.claim], "The run must expose its claim and runner.")
        #expect(executions.compactMap(\.result) == (result.map { [$0] } ?? []))
    }

    static func withFileStore(_ body: (FileLedgerStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GH-289-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl")))
    }

    static func ledgerForDisplay(_ kinds: [EventKind], node: NodeID?) throws -> Ledger {
        let store = InMemoryLedgerStore()
        var previousHash = RecordedEvent.genesisHash
        let records = kinds.enumerated().map { position, kind in
            let record = RecordedEvent(position: position, event: LedgerEvent(node: node, by: .reconciler, kind: kind),
                                       previousHash: previousHash)
            previousHash = record.hash
            return record
        }
        store.append(records)
        return try Ledger(store: store)
    }

    @MainActor
    static func paneText(_ ledger: Ledger, kind: LedgerEventKind) async throws -> String {
        let model = HarnessViewModel()
        await model.refreshLedger(from: ledger)
        await model.ledgerPage.selectKind(kind)
        return try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1250, height: 510))
    }
}
