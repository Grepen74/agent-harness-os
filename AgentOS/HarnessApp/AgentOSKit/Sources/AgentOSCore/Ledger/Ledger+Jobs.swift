import Foundation

extension Ledger {
    package static let expiredLocalClaim = "abandoned: claim expired (harness restarted)"

    /// Persist open claim closures with their run's outcome so no result can arrive between the two writes.
    func claimClosures(forFinishesIn events: [LedgerEvent]) -> [LedgerEvent] {
        let state = workingState()
        var closed: Set<String> = []
        var closures: [LedgerEvent] = []
        for event in events {
            guard case .runFinished(let run, _) = event.kind else { continue }
            for execution in state.jobExecutions(for: run) {
                guard case .open = execution.status, closed.insert(execution.job.id).inserted else { continue }
                closures.append(LedgerEvent(node: execution.job.node, by: .reconciler,
                                            kind: .jobClaimClosed(jobID: execution.job.id, claimID: execution.claim.id),
                                            at: event.at))
            }
        }
        return closures
    }

    package func recoverAuxiliaryAgentRuns(excluding liveRuns: Set<RunID> = [],
                                           includingPreviews: Bool = false) throws -> [RunID] {
        try recoverRepositoryBaselines()
        let state = workingState()
        let primary = Set(state.running.compactMap { $0.activeRun?.run })
        let previews = Set(state.runningPreviews.values.map(\.run))
        let candidates = state.jobHistory.unfinishedRuns.subtracting(primary).subtracting(liveRuns)
        var reclaimed: [RunID] = []
        for run in candidates.sorted() {
            let isPreview = previews.contains(run)
            guard includingPreviews || !isPreview else { continue }
            guard let job = state.jobExecutions(for: run).first?.job,
                  job.parentRun.map({ !liveRuns.contains($0) }) ?? true else { continue }
            try append([LedgerEvent(node: isPreview ? nil : job.node, by: .reconciler,
                                    kind: .runFinished(run: run, outcome: Self.expiredLocalClaim))])
            reclaimed.append(run)
        }
        return reclaimed
    }

    package func recoverRepositoryBaselines() throws {
        while let id = interruptedRepositoryBaselines.first {
            if let execution = workingState().jobHistory.byID[id], case .open = execution.status {
                try closeJobClaim(jobID: id, claimID: execution.claim.id)
            }
            interruptedRepositoryBaselines.removeFirst()
        }
    }

    /// Gives a new job ID one exclusive claim. A new execution attempt uses a new job ID.
    public func issueJob(_ job: Job, claim: JobClaim) throws {
        try appendIssuingJob([], job: job, claim: claim, expecting: [:], runBudget: nil)
    }

    public func closeJobClaim(jobID: String, claimID: String) throws {
        let execution = try jobExecution(jobID: jobID, claimID: claimID)
        guard case .open = execution.status else {
            throw LedgerError.notAllowed("Job \(jobID) has no open claim to close.")
        }
        try appendJobEvent(node: execution.job.node, kind: .jobClaimClosed(jobID: jobID, claimID: claimID))
    }

    public func acceptJobResult(_ result: JobResult) throws -> UUID {
        let supported = JobResult.currentContractVersion
        guard result.contractVersion == supported else {
            throw LedgerError.notAllowed(
                "Result contract version \(result.contractVersion) is unsupported; supported version: \(supported).")
        }
        let execution = try jobExecution(jobID: result.jobID, claimID: result.claimID)
        guard result.runnerID == execution.claim.runnerID else {
            throw LedgerError.notAllowed("Runner ID \(result.runnerID) does not match the claim for job \(result.jobID).")
        }
        switch execution.status {
        case .closed:
            throw LedgerError.notAllowed("The claim for job \(result.jobID) was closed without a result.")
        case .accepted(let accepted, let acknowledgement):
            guard result == accepted else {
                throw LedgerError.notAllowed("Job \(result.jobID) already has a different accepted result.")
            }
            return acknowledgement
        case .open:
            try Task.checkCancellation()
            return try appendJobEvent(node: execution.job.node, kind: .jobResultAccepted(job: execution.job, result: result))
        }
    }

    private func jobExecution(jobID: String, claimID: String) throws -> JobExecution {
        guard let execution = workingState().jobHistory.byID[jobID] else {
            throw LedgerError.notAllowed("Unknown job \(jobID).")
        }
        guard claimID == execution.claim.id else {
            throw LedgerError.notAllowed("Claim ID \(claimID) does not match the claim for job \(jobID).")
        }
        return execution
    }
}
