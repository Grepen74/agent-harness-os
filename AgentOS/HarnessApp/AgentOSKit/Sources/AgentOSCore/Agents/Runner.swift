import Foundation

public protocol Runner: Sendable {
    var id: String { get }

    func runAgent<Value: Sendable>(_ job: Job, claim: JobClaim, in directory: URL?, log: URL?,
                                   operation: @Sendable () async throws -> Value) async throws -> AgentJobExecution<Value>

    func runCheck(_ job: Job, claim: JobClaim, in directory: URL, log: URL?,
                  checks: any CheckRunner) async throws -> JobResult
}

public extension Runner {
    func runCheck(_ job: Job, claim: JobClaim, in directory: URL, log: URL?,
                  checks: any CheckRunner) async throws -> JobResult {
        guard case .check = job.kind, let commit = job.startingCommit,
              claim.jobID == job.id, claim.runnerID == id else {
            throw AgentFailure("The claim does not authorize runner \(id) to check job \(job.id).")
        }
        try Task.checkCancellation()
        let versions = await checks.toolVersions(in: directory, log: log)
        try Task.checkCancellation()
        let output = await checks.runChecks(in: directory, only: job.checkSuite, log: log)
        try Task.checkCancellation()
        let outcome: String
        if output.passed { outcome = "passed" }
        else if case .runnerCrash = output.failureKind { outcome = "runner crash" }
        else { outcome = "failed" }
        return JobResult(contractVersion: JobResult.currentContractVersion, jobID: job.id, claimID: claim.id,
                         runnerID: id, outcome: outcome, output: output.log, commitReferences: [commit],
                         evidenceFiles: [], toolVersions: versions, runtimeVersions: [:], checkOutput: output)
    }
}

public struct AgentJobExecution<Value: Sendable>: Sendable {
    public let value: Result<Value, any Error>
    public let result: JobResult

    public init(value: Result<Value, any Error>, result: JobResult) {
        self.value = value
        self.result = result
    }
}

/// Shared in-process execution, including for Core clients that don't depend on the real-repo adapters.
package struct InProcessAgentRunner: Runner {
    package let id: String
    private let head: @Sendable (URL) async throws -> String?
    private let evidence: @Sendable (URL) throws -> [StoredArtifact]
    private let readLog: @Sendable (URL) throws -> String?

    package init(id: String, head: @escaping @Sendable (URL) async throws -> String?,
                 evidence: @escaping @Sendable (URL) throws -> [StoredArtifact] = { _ in [] },
                 readLog: @escaping @Sendable (URL) throws -> String? = { _ in nil }) {
        self.id = id
        self.head = head
        self.evidence = evidence
        self.readLog = readLog
    }

    package func runAgent<Value: Sendable>(_ job: Job, claim: JobClaim, in directory: URL?, log: URL?,
                                           operation: @Sendable () async throws -> Value) async throws
        -> AgentJobExecution<Value> {
        guard claim.jobID == job.id, claim.runnerID == id else {
            throw AgentFailure("The claim does not authorize runner \(id) for job \(job.id).")
        }
        if case .check = job.kind { throw AgentFailure("Job \(job.id) does not authorize an agent invocation.") }
        try Task.checkCancellation()
        let recording = AgentRunRecording.current ?? AgentRunRecording(runID: job.run)
        let value: Result<Value, any Error>
        do {
            value = .success(try await AgentRunRecording.$current.withValue(recording) { try await operation() })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            value = .failure(error)
        }
        try Task.checkCancellation()
        let runtime = recording.finalRuntimeResult
        let outcome: AgentRuntimeOutcome = switch value {
        case .success: runtime?.outcome ?? .finished
        case .failure(let error):
            if let runtime, runtime.outcome != .finished { runtime.outcome }
            else if (error as? AgentFailure)?.outOfTime == true { .timedOut(String(describing: error)) }
            else { .failed(String(describing: error)) }
        }
        let commit: String?
        let files: [StoredArtifact]
        if let directory, job.kind != .lessonWriter {
            commit = try await head(directory)
            files = try evidence(directory)
        } else {
            commit = nil
            files = []
        }
        let output: String
        if let runtime {
            output = runtime.output
        } else if case .success(let text as String) = value {
            output = text
        } else if let log, let text = try readLog(log) {
            output = text
        } else {
            output = ""
        }
        try Task.checkCancellation()
        return AgentJobExecution(value: value, result: JobResult(
            contractVersion: JobResult.currentContractVersion, jobID: job.id, claimID: claim.id, runnerID: id,
            outcome: outcome.summary, output: output, commitReferences: commit.map { [$0] } ?? [],
            evidenceFiles: files, toolVersions: [:], runtimeVersions: runtime.map { [$0.runtimeName: $0.runtimeVersion] } ?? [:],
            model: runtime?.model))
    }
}
