import Foundation

package struct ClaimedCheck: Sendable {
    package let job: Job
    package let claim: JobClaim

    package init(kind: JobCheckKind, node: NodeID?, run: RunID, commit: String, suite: String?,
                 runner: any Runner, requirements: [String: String] = [:], policyFingerprint: String = "") {
        job = Job(id: UUID().uuidString, node: node, run: run, kind: .check(kind), startingCommit: commit,
                  requirements: requirements, policyFingerprint: policyFingerprint, checkSuite: suite)
        claim = JobClaim(id: UUID().uuidString, jobID: job.id, runnerID: runner.id)
    }

    package func execute(on runner: any Runner, ledger: Ledger, checks: any CheckRunner, in directory: URL,
                         log: URL?) async throws -> CheckOutput {
        let result = try await runner.runCheck(job, claim: claim, in: directory, log: log, checks: checks)
        guard result.jobID == job.id, result.claimID == claim.id, result.runnerID == claim.runnerID,
              let output = result.checkOutput else {
            throw AgentFailure("Runner \(runner.id) returned an invalid check result for job \(job.id).")
        }
        _ = try await ledger.acceptJobResult(result)
        return output
    }
}

extension Reconciler {
    struct CheckRun {
        let node: NodeState
        let run: RunID
        let log: URL?
        var additionalLogs: [URL] = []
    }

    func runClaimedCheck(_ kind: JobCheckKind, _ run: CheckRun, commit: String, in directory: URL,
                         only suite: String? = nil) async throws -> CheckOutput {
        let workflow = await effectivePolicy(for: run.node.id)
        let configuration = try agentConfiguration(run.run, role: .verifier, settings: nil, node: run.node, effective: workflow)
        let policy = configuration.compactMap { event -> String? in
            guard case .runConfigurationRecorded(_, _, let parts) = event else { return nil }
            return Hashing.sha256(Data(parts.effectivePolicyJSON.utf8))
        }.first ?? ""
        let check = ClaimedCheck(kind: kind, node: run.node.id, run: run.run, commit: commit, suite: suite, runner: runner,
                                 requirements: ["specHash": run.node.spec.specHash, "profile": run.node.spec.profile],
                                 policyFingerprint: policy)
        try await ledger.issueJob(check.job, claim: check.claim)
        let output = try await check.execute(on: runner, ledger: ledger, checks: checks, in: directory, log: run.log)
        if !output.log.isEmpty {
            for log in run.additionalLogs { AgentLog.append(output.log, to: log) }
        }
        return output
    }
}
