extension WorkingState {
    /// Jobs for a run in issuance order. Older runs without job events have no executions.
    public func jobExecutions(for run: RunID) -> [JobExecution] {
        jobHistory.executions(for: run)
    }
}

struct JobHistory: Sendable {
    private(set) var byID: [String: JobExecution] = [:]
    private var idsByRun: [RunID: [String]] = [:]
    private var startedRuns: Set<RunID> = []
    var unfinishedRuns: Set<RunID> { startedRuns.intersection(idsByRun.keys) }

    func executions(for run: RunID) -> [JobExecution] {
        idsByRun[run, default: []].compactMap { byID[$0] }
    }

    mutating func apply(_ event: LedgerEvent) {
        switch event.kind {
        case .jobIssued(let job, let claim):
            byID[job.id] = JobExecution(job: job, claim: claim)
            idsByRun[job.run, default: []].append(job.id)
        case .jobClaimClosed(let jobID, _):
            byID[jobID]?.status = .closed
        case .jobResultAccepted(let job, let result):
            byID[job.id]?.status = .accepted(result, acknowledgement: event.id)
        case .runStarted(let run, _):
            startedRuns.insert(run)
        case .runFinished(let run, _):
            startedRuns.remove(run)
        default:
            break
        }
    }
}
