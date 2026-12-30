// API: Runner.runAgent executes a local invocation under a Job and JobClaim and returns its JobResult.
// Reconciler accepts an injected Runner, including for runLessonWriter; Ledger refuses late deliveries.
// Job.startingCommit is optional and JobResult adds the observed model to the existing result contract.
// Review structurally that LocalRunner has no ledger/tracker dependency and that the lessons command
// uses the same claimed launch path. The suite exercises the runner and its effects.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_290Tests {
    @Test(arguments: Scenario.allCases)
    func everyRoleReceivesADurableClaimBeforeInvocationAndAcceptsBeforeOutcome(_ scenario: Scenario) async throws {
        let fixture = try Fixture(pipeline: scenario.pipeline, review: scenario == .testReview)
        defer { fixture.remove() }

        let node: NodeID?
        switch scenario {
        case .lesson:
            node = nil
            let answer = try await withHangGuard("run the lesson writer") {
                try await fixture.reconciler.runLessonWriter(in: fixture.workspace.root) { log in
                    try await fixture.agents.enter(.lesson, node: nil, log: log)
                    return "Prefer focused tests."
                }
            }
            #expect(answer == "Prefer focused tests.")
        case .preview:
            let ticket = await fixture.ticket("Preview")
            node = "wn-\(ticket.key)"
            await fixture.agents.markPreview("wn-\(ticket.key)")
            await fixture.label("harness:preview", ticket: ticket.key)
            try await fixture.round(waiting: true)
            #expect(await fixture.ledger.workingState().node(forTicket: ticket.key) == nil)
        case .breakdown:
            node = try await fixture.seed("Composite", kind: .composite, gate: .breakdown).id
            try await fixture.round(waiting: true)
        case .testAuthor, .testReview:
            node = try await fixture.seed("Tests", gate: .breakdown).id
            try await fixture.round(waiting: true)
        case .implementer:
            node = try await fixture.seed("Implementation", phase: .ready, gate: .build).id
            try await fixture.round(waiting: true)
        case .owner:
            node = try await fixture.seed("Owner", gate: .build).id
            try await fixture.round(waiting: true)
        case .changeReview:
            let spec = try await fixture.seed("Review", phase: .checking, gate: .build)
            node = spec.id
            try await fixture.write(spec.id, .changeSubmitted(run: "previous-builder", commit: "candidate"))
            try await fixture.round(waiting: true)
        case .diagnosis:
            let spec = try await fixture.seed("Diagnosis")
            node = spec.id
            try await fixture.write(spec.id, .flagSet(.escalated, reason: "The check runner failed."))
            try await fixture.round(waiting: true)
        }

        let calls = await fixture.agents.calls
        let entries = calls.filter { $0.scenario == scenario }
        try #require(entries.count == 1, "Expected exactly one \(scenario) agent invocation, saw \(calls.map(\.scenario))")
        let entry = try #require(entries.first)
        let atEntry = entry.batches.flatMap { $0 }
        let issued = try #require(Self.issued(in: atEntry).first {
            $0.job.kind == scenario.jobKind && (scenario == .preview || $0.job.node == node) &&
                (entry.run == nil || $0.job.run == entry.run)
        }, "The job and claim must already be in the store when the \(scenario) agent is called")
        let dispatched = await fixture.runner.dispatches
        #expect(dispatched.contains { $0.job.id == issued.job.id && $0.claim == issued.claim },
                "The harness must dispatch the claim through its Runner")
        #expect(issued.claim.jobID == issued.job.id)
        #expect(!issued.claim.id.isEmpty)
        #expect(issued.claim.runnerID == Fixture.runnerID)
        if scenario == .preview {
            #expect(issued.job.startingCommit == nil, "The preview has no checkout in this fixture")
        } else if scenario == .implementer {
            #expect(issued.job.startingCommit == "starting-tree", "A job with a checkout records its starting tip")
        }

        let issuance = try #require(entry.batches.first { $0.contains { $0.position == issued.position } })
        let startedRole = try #require(issuance.compactMap { record -> AgentRole? in
            guard case .runStarted(let run, let role) = record.event.kind, run == issued.job.run else { return nil }
            return role
        }.first, "runStarted and jobIssued must be part of one LedgerStore append")
        #expect(scenario == .lesson || startedRole == scenario.role)
        #expect(issuance.contains { record in
            guard case .runStarted(let run, _) = record.event.kind, run == issued.job.run else { return false }
            return record.event.node == node || (scenario == .preview && record.event.node == nil)
        }, "runStarted and jobIssued must be part of one LedgerStore append")
        #expect(Self.accepted(in: atEntry, for: issued).isEmpty, "The run has not completed yet")

        let history = try fixture.store.loadAll()
        let applied = Self.accepted(in: history, for: issued)
        try #require(applied.count == 1, "The result for \(scenario) must be accepted exactly once")
        let accepted = try #require(applied.first)
        if case .jobResultAccepted(let job, let result) = accepted.event.kind {
            #expect(job == issued.job)
            #expect(result.jobID == issued.job.id)
            #expect(result.claimID == issued.claim.id)
            #expect(result.runnerID == issued.claim.runnerID)
        }
        let outcome = try #require(history.first {
            ($0.event.node == node || scenario == .preview) &&
                scenario.isFirstRoleOutcome($0.event.kind, run: issued.job.run)
        }, "Expected a durable outcome for \(scenario)")
        #expect(issued.position < accepted.position)
        #expect(accepted.position < outcome.position, "Accept the result before applying its role outcome")
        try Self.expectTelemetry(in: history, run: issued.job.run, role: startedRole, log: entry.log)
    }

    @Test func localRunnerReturnsActualOutputCommitEvidenceAndRuntimeWithoutPublishing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let spec = try await fixture.seed("Local execution")
        let before = try fixture.store.loadAll().map(\.event.id)
        let directory = try await fixture.workspace.createWorktree(for: spec.id)
        let log = directory.appending(path: "agent.log")
        let runtime = EvidenceRuntime(workspace: fixture.workspace, outcome: .finished)
        let implementer = runtime.implementer
        let version = JobResult.currentContractVersion
        let job = Job(contractVersion: version, id: "local-job", node: spec.id, run: "local-run",
                      kind: .agent(.implementer), startingCommit: try await fixture.workspace.head(of: directory),
                      requirements: [:], policyFingerprint: "fixture-policy")
        let claim = JobClaim(contractVersion: version, id: "local-claim", jobID: job.id, runnerID: Fixture.runnerID)
        let task = AgentTask(spec: spec, run: job.run, directory: directory,
                             testFolder: fixture.workspace.testFolder(for: spec),
                             scratchDirectory: directory.appending(path: "scratch"), log: log)
        let runner: any AgentOSCore.Runner = LocalRunner(id: Fixture.runnerID, workspace: fixture.workspace)
        let execution = try await withHangGuard("execute a claimed job on the local runner") {
            try await runner.runAgent(job, claim: claim, in: directory, log: log) {
                try await implementer.implement(task)
            }
        }

        let result = execution.result
        #expect(await runtime.requestedModels == ["requested-model"])
        #expect(result.jobID == job.id)
        #expect(result.claimID == claim.id)
        #expect(result.runnerID == Fixture.runnerID)
        #expect(result.output == EvidenceRuntime.output)
        #expect(result.outcome == "finished")
        #expect(result.commitReferences.contains(EvidenceRuntime.commit))
        #expect(result.runtimeVersions["fixture-runtime"] == "7.4.2")
        #expect(result.model == "actual-model")
        #expect(await fixture.workspace.sharedMoves.isEmpty, "A runner cannot publish or land shared branches")
        #expect(try fixture.store.loadAll().map(\.event.id) == before,
                "Running an agent directly must not write its harness's ledger")
        let evidence = try #require(result.evidenceFiles.first {
            URL(fileURLWithPath: $0.path).lastPathComponent.hasSuffix(EvidenceRuntime.evidenceName)
        }, "The result must reference the evidence the agent left on its branch")
        #expect(evidence.sha256 == Hashing.sha256(EvidenceRuntime.evidenceBytes))
    }

    @Test func failedClaimedRuntimeRunIsRecordedAsFailed() async throws {
        let fixture = try Fixture(implementer: {
            EvidenceRuntime(workspace: $0, outcome: .failed("the runtime could not complete")).implementer
        })
        defer { fixture.remove() }
        let spec = try await fixture.seed("Failed execution", phase: .ready, gate: .build)
        try await fixture.advanceUntilFinished([spec.id])

        let history = try fixture.store.loadAll()
        let finished = try #require(Self.finished(in: history, node: spec.id).first)
        #expect(finished.outcome.lowercased().contains("failed"), "The failed agent must not be recorded as a successful run")
        #expect(Self.issued(in: history).contains {
            $0.job.node == spec.id && $0.job.run == finished.run && $0.job.kind == .agent(.implementer)
        }, "The failed implementer must have run under a claim")
    }

    @Test func roundReturnsAndAdvancesAnotherNodeWhileAnAgentIsHeld() async throws {
        let fixture = try Fixture(limit: 2)
        let barrier = Barrier()
        defer { barrier.release.open(); fixture.remove() }
        let held = try await fixture.seed("Held", phase: .ready, gate: .build)
        await fixture.agents.hold(held.id, at: barrier)
        try await fixture.round()
        try await barrier.entered.wait(for: "the first implementer to reach its gate")

        let unrelated = try await fixture.seed("Unrelated", phase: .ready, gate: .build)
        try await fixture.advanceUntilFinished([unrelated.id])
        let history = try fixture.store.loadAll()
        #expect(!Self.finished(in: history, node: unrelated.id).isEmpty)
        #expect(Self.finished(in: history, node: held.id).isEmpty)
        #expect(!barrier.release.isOpen)
        let job = try #require(Self.issued(in: history).first { $0.job.node == unrelated.id })
        #expect(Self.accepted(in: history, for: job).count == 1)

        barrier.release.open()
        try await fixture.drain(held.id)
    }

    @Test func stopLabelCancelsTheClaimAndDiscardsAnAgentReturnAfterCancellation() async throws {
        let fixture = try Fixture(limit: 2)
        let barrier = Barrier()
        let otherBarrier = Barrier()
        defer { barrier.release.open(); otherBarrier.release.open(); fixture.remove() }
        let spec = try await fixture.seed("Stoppable", phase: .ready, gate: .build)
        await fixture.agents.hold(spec.id, at: barrier)
        try await fixture.round()
        try await barrier.entered.wait(for: "the stoppable implementer to start")
        let other = try await fixture.seed("Not stopped", phase: .ready, gate: .build)
        await fixture.agents.hold(other.id, at: otherBarrier)
        try await fixture.round()
        try await otherBarrier.entered.wait(for: "the other ticket's implementer to start")
        let before = try fixture.store.loadAll()
        await fixture.label("harness:stop", ticket: fixture.ticketKey(for: spec))
        try await fixture.round()

        let after = try fixture.store.loadAll()
        try #require(after.contains {
            if case .signalAccepted(let ticket, let command, _) = $0.event.kind {
                return ticket == fixture.ticketKey(for: spec) && command.label == "harness:stop"
            }
            return false
        }, "The human's harness:stop signal must be accepted")
        try await barrier.cancelled.wait(for: "cancellation to reach the agent")
        try await fixture.advanceUntilFinished([spec.id])
        try await fixture.drain(spec.id)
        let history = try fixture.store.loadAll()
        let issued = try #require(Self.issued(in: before).first { $0.job.node == spec.id })
        let endings = Self.finished(in: history, node: spec.id).filter { $0.run == issued.job.run }
        #expect(endings.count == 1)
        #expect(endings.first?.outcome.lowercased().contains("stopped") == true)
        #expect(!otherBarrier.cancelled.isOpen)
        #expect(Self.finished(in: history, node: other.id).isEmpty)
        otherBarrier.release.open()
        try await fixture.advanceUntilFinished([other.id])
        #expect(try Self.accepted(in: fixture.store.loadAll(), for: issued).isEmpty)
    }

    @Test func restartAbandonsAnOpenLocalClaimAndRefusesItsLateResult() async throws {
        let fixture = try Fixture()
        let barrier = Barrier()
        defer { barrier.release.open(); fixture.remove() }
        let spec = try await fixture.seed("Interrupted", phase: .ready, gate: .build)
        await fixture.agents.hold(spec.id, at: barrier)
        try await fixture.round()
        try await barrier.entered.wait(for: "the interrupted agent to reach its gate")

        let replayStore = try RecordingStore(replaying: fixture.store.batches)
        let replayLedger = try Ledger(store: replayStore)
        let restarted = fixture.makeReconciler(ledger: replayLedger)
        barrier.release.open()
        try await fixture.drain(spec.id)
        let before = try replayStore.loadAll()
        try #require(Self.finished(in: before, node: spec.id).isEmpty)
        _ = try await withHangGuard("recover the interrupted run") { await restarted.recoverAfterRestart() }
        let abandoned = try #require(Self.finished(in: replayStore.loadAll(), node: spec.id).first)
        #expect(abandoned.outcome == "abandoned: claim expired (harness restarted)")
        let issued = try #require(Self.issued(in: before).first { $0.job.node == spec.id },
                                  "The interrupted run must have a persisted claim to expire")
        #expect(Self.accepted(in: before, for: issued).isEmpty)
        #expect(abandoned.run == issued.job.run)
        let late = JobResult(contractVersion: JobResult.currentContractVersion, jobID: issued.job.id,
                             claimID: issued.claim.id, runnerID: issued.claim.runnerID,
                             outcome: "finished", output: "arrived after restart", commitReferences: ["late-commit"],
                             evidenceFiles: [], toolVersions: [:], runtimeVersions: ["fixture-runtime": "7.4.2"])
        do {
            _ = try await replayLedger.acceptJobResult(late)
            Issue.record("A result arriving after its claim expired must be refused")
        } catch LedgerError.notAllowed(let reason) {
            let diagnostic = reason.lowercased()
            #expect(["late", "expired", "closed", "abandoned", "no open claim"].contains { diagnostic.contains($0) })
        }
        let history = try replayStore.loadAll()
        #expect(Self.accepted(in: history, for: issued).isEmpty)
        #expect(Self.finished(in: history, node: spec.id).filter { $0.run == abandoned.run }.count == 1)
    }

    @Test(arguments: [1, 2])
    func claimLimitAndHumanGatesHoldAcrossRoundsAndLogsAreLive(_ limit: Int) async throws {
        let fixture = try Fixture(limit: limit)
        let ready = try await fixture.readyLeaves(limit + 1)
        let barrier = Barrier()
        defer { barrier.release.open(); fixture.remove() }
        for leaf in ready { await fixture.agents.hold(leaf.id, at: barrier) }
        let breakdown = try await fixture.seed("Wait for breakdown", kind: .composite)
        let build = try await fixture.seed("Wait for build", phase: .ready)

        try await fixture.round()
        try await eventually("all \(limit) agent slots to be filled") {
            if await fixture.agents.calls.filter({ $0.scenario == .implementer }).count >= limit { return true }
            try await fixture.round()
            return false
        }
        try await fixture.round()
        let heldHistory = try fixture.store.loadAll()
        let heldJobs = Self.issued(in: heldHistory).filter { Self.isAgentJob($0.job) }
        #expect(heldJobs.count == limit, "No more claims can be issued while all slots are held")
        let calls = await fixture.agents.calls
        for entry in calls {
            let log = try #require(entry.log, "The agent should have a live log before returning")
            #expect(try String(contentsOf: log, encoding: .utf8).contains(Agents.output))
        }
        #expect(!heldJobs.contains { $0.job.node == breakdown.id || $0.job.node == build.id })

        barrier.release.open()
        try await fixture.advanceUntilFinished(Set(ready.map(\.id)))
        try await fixture.round(waiting: true)
        let drained = Self.issued(in: try fixture.store.loadAll()).filter { Self.isAgentJob($0.job) }
        #expect(Set(drained.compactMap(\.job.node)) == Set(ready.map(\.id)))
        await fixture.label("harness:breakdown", ticket: fixture.ticketKey(for: breakdown))
        await fixture.label("harness:build", ticket: fixture.ticketKey(for: build))
        try await fixture.advanceUntilFinished([breakdown.id, build.id])
        let history = try fixture.store.loadAll()
        let allJobs = Self.issued(in: history)
        for (spec, gate, role) in [(breakdown, Gate.breakdown, AgentRole.decomposer), (build, .build, .implementer)] {
            let approval = try #require(history.first {
                guard $0.event.node == spec.id, $0.event.by == Fixture.person,
                      case .gateOpened(let opened) = $0.event.kind else { return false }
                return opened == gate
            })
            let issued = try #require(allJobs.first { $0.job.node == spec.id && $0.job.kind == .agent(role) })
            #expect(approval.position < issued.position)
        }
        Self.expectClaimPeak(in: history, limit: limit)
    }
}
