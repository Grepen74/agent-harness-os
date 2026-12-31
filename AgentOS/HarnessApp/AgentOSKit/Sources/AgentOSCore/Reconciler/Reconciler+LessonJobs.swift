import Foundation

extension Reconciler {
    struct LessonRun: Sendable {
        let cancel: @Sendable () -> Void
        let wait: @Sendable () async -> Void
    }

    public func runLessonWriter<Value: Sendable>(in directory: URL,
                                                 operation: @Sendable @escaping (URL?) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let run = Self.newRunID()
        let events = try await agentRunStarted(run, .diagnoser)
        try Task.checkCancellation()
        guard slotsInUse < max(1, policy.maxParallelAgents), shutdownReason == nil, quietLandings == 0 else {
            throw AgentFailure("No agent slot is available for the lesson writer.")
        }
        let task = Task {
            defer { self.lessonRuns[run] = nil }
            return try await Self.runLessonJob(run: run, configuration: events, ledger: ledger, runner: runner,
                                               artifacts: artifacts, directory: directory, budget: runBudget,
                                               runtimeVersion: agentRuntimeVersion, operation: operation)
        }
        lessonRuns[run] = LessonRun(cancel: { task.cancel() }, wait: { _ = await task.result })
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    package static func runLessonWriter<Value: Sendable>(in directory: URL, ledger: Ledger, runner: any Runner,
                                                         artifacts: any ArtifactStore, configuration: RunConfigurationParts,
                                                         operation: @Sendable (URL?) async throws -> Value) async throws -> Value {
        let run = newRunID()
        let events: [EventKind] = [
            .runStarted(run: run, role: configuration.role),
            .runConfigurationRecorded(run: run, fingerprint: Hashing.sha256(Hashing.canonicalJSON(configuration)),
                                      parts: configuration)
        ]
        return try await runLessonJob(run: run, configuration: events, ledger: ledger, runner: runner,
                                       artifacts: artifacts, directory: directory, budget: nil,
                                       runtimeVersion: configuration.agentRuntimeVersion, operation: operation)
    }

    private static func runLessonJob<Value: Sendable>(
        run: RunID, configuration: [EventKind], ledger: Ledger, runner: any Runner, artifacts: any ArtifactStore,
        directory: URL, budget: RunBudget?, runtimeVersion: String,
        operation: @Sendable (URL?) async throws -> Value
    ) async throws -> Value {
        let log = try artifacts.liveFile(named: "lesson-\(run).log")
        let job = AgentJobClaim(node: nil, run: run, kind: .lessonWriter, startingCommit: nil,
                                configuration: configuration, runnerID: runner.id)
        func events(_ kinds: [EventKind]) -> [LedgerEvent] {
            kinds.map { LedgerEvent(node: nil, by: .reconciler, kind: $0) }
        }
        try await ledger.appendIssuingJob(events(configuration), job: job.job, claim: job.claim,
                                          expecting: [:], runBudget: budget)
        let recording = AgentRunRecording(runID: run, runtimeVersion: runtimeVersion)
        let result: Result<Value, any Error>
        do {
            result = .success(try await AgentRunRecording.$current.withValue(recording) {
                try await job.execute(on: runner, ledger: ledger, in: directory, log: log) { try await operation(log) }
            })
        } catch {
            result = .failure(error)
        }
        var finish = recording.guardHits.map { EventKind.guardHitRecorded(run: run, hit: $0.hit) }
        if let settings = recording.fellBack { finish.append(.agentConfigured(run: run, settings: settings)) }
        if let configuration = await executedConfigurationEvent(recording, ledger: ledger, run: run) {
            finish.append(configuration)
        }
        if let usage = recording.usage { finish.append(agentUsageEvent(usage, run: run)) }
        let outcome: String = switch result {
        case .success: "lesson writer returned"
        case .failure(let error): Task.isCancelled || error is CancellationError ? "stopped" : "failed: \(error)"
        }
        finish.append(.runFinished(run: run, outcome: outcome))
        try await ledger.append(events(finish))
        return try result.get()
    }
}
