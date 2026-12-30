import Foundation

struct AgentJobClaim: Sendable {
    let job: Job
    let claim: JobClaim

    init(node: NodeID?, run: RunID, kind: JobKind, startingCommit: String?, requirements: [String: String] = [:],
         configuration: [EventKind],
         runnerID: String, parentRun: RunID? = nil) {
        let policy = configuration.compactMap { event -> String? in
            guard case .runConfigurationRecorded(_, _, let parts) = event else { return nil }
            return Hashing.sha256(Data(parts.effectivePolicyJSON.utf8))
        }.first ?? ""
        job = Job(id: UUID().uuidString, node: node, run: run, kind: kind,
                  startingCommit: startingCommit, requirements: requirements, policyFingerprint: policy, parentRun: parentRun)
        claim = JobClaim(id: UUID().uuidString, jobID: job.id, runnerID: runnerID)
    }

    func execute<Value: Sendable>(on runner: any Runner, ledger: Ledger, in directory: URL?, log: URL?,
                                  operation: @Sendable () async throws -> Value) async throws -> Value {
        let execution = try await runner.runAgent(job, claim: claim, in: directory, log: log, operation: operation)
        try Task.checkCancellation()
        let result = execution.result
        guard result.jobID == job.id, result.claimID == claim.id, result.runnerID == claim.runnerID else {
            throw AgentFailure("Runner \(runner.id) returned a result for a different claim than job \(job.id).")
        }
        _ = try await ledger.acceptJobResult(result)
        return try execution.value.get()
    }
}

extension Reconciler {
    func startAgentJob(_ run: RunID, _ role: AgentRole, node: NodeState?, proposedSpec: NodeSpec? = nil,
                       startingCommit: String? = nil, before: [EventKind] = [], after: [EventKind] = [],
                       parentRun: RunID? = nil) async throws -> AgentJobClaim {
        let events = try await agentRunStarted(run, role, node: node)
        let spec = node?.spec ?? proposedSpec
        let requirements = spec.map { ["specHash": $0.specHash, "profile": $0.profile] } ?? [:]
        let claim = AgentJobClaim(node: spec?.id, run: run, kind: .agent(role), startingCommit: startingCommit,
                                  requirements: requirements,
                                  configuration: events, runnerID: runner.id, parentRun: parentRun)
        try await write(node?.id, by: .reconciler, before + events + after,
                        expecting: parentRun == nil ? node?.version : nil, continuingRun: parentRun != nil, issuing: claim)
        return claim
    }

    // Setup that fails before an agent can be dispatched still has a workflow outcome, but no agent claim.
    func startFailedAgentSetup(_ run: RunID, _ role: AgentRole, node: NodeState,
                               before: [EventKind] = [], after: [EventKind] = []) async throws {
        let events = try await agentRunStarted(run, role, node: node)
        try await write(node.id, by: .reconciler, before + events + after,
                        expecting: node.version)
    }

    func invokeAgent<Value: Sendable>(_ claim: AgentJobClaim, node: NodeID?, in directory: URL?, log: URL?,
                                      operation: @Sendable () async throws -> Value) async throws -> Value {
        try await recordingFallback(node, run: claim.job.run) {
            try await claim.execute(on: runner, ledger: ledger, in: directory, log: log, operation: operation)
        }
    }

    func finishAuxiliaryAgent(_ run: RunID, node: NodeID?, outcome: String) async throws {
        try await ledger.append([LedgerEvent(node: node, by: .reconciler, kind: .runFinished(run: run, outcome: outcome))])
    }
}
