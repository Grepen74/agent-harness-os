import Foundation

extension Ledger {
    /// Gives a new job ID one exclusive claim. A new execution attempt uses a new job ID.
    public func issueJob(_ job: Job, claim: JobClaim) throws {
        guard claim.jobID == job.id else {
            throw LedgerError.notAllowed("Claim job ID \(claim.jobID) does not match job \(job.id).")
        }
        guard workingState().jobHistory.byID[job.id] == nil else {
            throw LedgerError.notAllowed("Job \(job.id) already has an issued claim.")
        }
        try appendJobEvent(node: job.node, kind: .jobIssued(job: job, claim: claim))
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
