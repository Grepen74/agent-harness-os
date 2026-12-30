import Foundation

extension Reconciler {
    /// A fresh file for the run's own output (see `AgentLog`). Not having one never stops the work.
    func agentLog(_ node: NodeState, _ run: RunID) -> URL? {
        try? artifacts.liveFile(named: AgentLog.fileName(node: node.id, run: run))
    }

    /// Agents may only change their own worktree and branch. Anything else in your repo (new or deleted branches,
    /// tags, stashes, config, hooks; not remote-tracking refs, which any worktree's fetch or push moves) means an
    /// agent got around its denied tools. With agents running side by side, the change can't be pinned on one:
    /// every agent that ran at the same time is named, and each of them notices the change itself too.
    func watchingUserGitState<T>(_ node: NodeState, run: RunID, _ agent: () async throws -> T) async throws -> T {
        // The span covers both snapshots: whatever changed between them happened during it.
        clock += 1
        agentRuns[run] = AgentRunSpan(ticket: node.displayName, start: clock)
        defer {
            clock += 1
            agentRuns[run]?.end = clock
            pruneAgentRuns()
        }
        let before = try await workspace.userGitState()
        let result = try await agent()
        try Task.checkCancellation()
        let after = try await workspace.userGitState()
        guard after != before, let mine = agentRuns[run] else { return result }
        let changed = Set(before).symmetricDifference(after).compactMap { $0.split(separator: " ").last.map(String.init) }
        let alongside = agentRuns.filter { $0.key != run && $0.value.start <= clock && ($0.value.end ?? .max) > mine.start }
            .map(\.value.ticket)
        throw UserGitStateChanged(names: Array(Set(changed)).sorted(), alongside: Array(Set(alongside)).sorted())
    }

    private func pruneAgentRuns() {
        guard let oldestWatch = agentRuns.values.filter({ $0.end == nil }).map(\.start).min() else {
            agentRuns.removeAll()
            return
        }
        agentRuns = agentRuns.filter { _, span in
            guard let end = span.end else { return true }
            return end > oldestWatch
        }
    }

    struct AgentRunSpan {
        let ticket: String
        let start: Int
        var end: Int?
    }

    func withScratchDirectory<T>(_ directory: URL, operation: () async throws -> T) async throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await operation()
    }

    func makeAgentContext(_ key: String) async -> AgentContext {
        let documents = workspace.designDocumentPaths
        guard let ticket = await tracker.ticket(key) else {
            return AgentContext(designDocumentPaths: documents)
        }
        var tickets = await tracker.contextTickets()
        var linkedCount = 0
        for reference in AgentContextBuilder.referencedKeys(in: ticket, repository: tracker.contextRepository) {
            if linkedCount == 10 { break }
            if tickets.contains(where: { $0.key == reference }) {
                linkedCount += 1
            } else if let linked = await tracker.ticket(reference) {
                tickets.append(linked)
                linkedCount += 1
            }
        }
        if let parent = ticket.parentKey {
            if !tickets.contains(where: { $0.key == parent }), let issue = await tracker.ticket(parent) {
                tickets.append(issue)
            }
            let state = await ledger.workingState()
            for sibling in state.nodes.values where sibling.ticket != key {
                guard let parentNode = state.node(forTicket: parent),
                      sibling.spec.parent == parentNode.id,
                      !tickets.contains(where: { $0.key == sibling.ticket }),
                      let issue = await tracker.ticket(sibling.ticket) else { continue }
                tickets.append(issue)
            }
        }
        return AgentContextBuilder.build(ticket: ticket, tickets: tickets, repository: tracker.contextRepository,
                                         designDocumentPaths: documents)
    }

    func makeTask(_ node: NodeState, run: RunID, in directory: URL, log: URL?,
                          for role: AgentRole, includeComments: Bool = true, unfinishedWork: [String] = [],
                          draftCheck: String? = nil, takenTestPaths: [String] = []) async -> AgentTask {
        let labels = await tracker.ticket(node.ticket)?.labels.map(\.name) ?? []
        let state = await ledger.workingState()
        let context = await makeAgentContext(node.ticket)
        var spec = node.spec
        if (role == .implementer || role == .owner), spec.integration, spec.kind == .leaf,
           let parent = spec.parent.flatMap({ state.nodes[$0] }) {
            let siblings = parent.children.filter { $0 != node.id }.flatMap { state.subtree(of: $0) }
            spec.touches = Set(spec.touches + siblings.flatMap(\.spec.touches)).sorted()
        }
        var earlierTestReviews: [[String]] = []
        var earlierBrokenTests: [String] = []
        if role == .testAuthor || (role == .owner && node.testsDigest == nil) {
            earlierTestReviews = await failedReviews(of: node.id, stage: .acceptanceTests).map(\.result.allFindings)
            // The latest round is the feedback itself.
            if let latest = earlierTestReviews.last, latest.joined(separator: "\n") == node.latestTestFeedback {
                earlierTestReviews.removeLast()
            }
            earlierBrokenTests = await brokenTestsSinceTestsStarted(node.id)
            if let latest = earlierBrokenTests.last, latest == node.latestTestFeedback { earlierBrokenTests.removeLast() }
        }
        let previousFailure: String?
        if role == .owner {
            previousFailure = await previousOwnerFailure(node)
        } else if role == .testAuthor {
            previousFailure = node.latestTestFeedback ?? node.recentFailures.last
        } else {
            previousFailure = node.latestReviewFeedback ?? node.openTestProblem ?? node.recentFailures.last
        }
        return AgentTask(
            spec: spec, run: run, directory: directory, testFolder: workspace.testFolder(for: node.spec),
            scratchDirectory: directory.appending(path: ".agentos/scratch/\(run)", directoryHint: .isDirectory),
            context: workspace.agentContext, attempt: node.failedAttempts + 1,
            // The test author needs the latest problem with its tests; older reports may be about tests since rewritten.
            previousFailure: previousFailure,
            simulationHints: Set(labels.filter { $0.hasPrefix("sim:") }), log: log,
            clarifications: state.clarifications(for: node.id), guesswork: effectivePolicy(for: node.id, in: state).guesswork,
            expectedAPI: node.expectedAPI, ticketKey: node.ticket,
            agentContext: includeComments ? context : context.withoutComments(), unfinishedWork: unfinishedWork,
            draftCheck: draftCheck, earlierTestReviews: earlierTestReviews, earlierBrokenTests: earlierBrokenTests,
            approvedTestUpdates: node.approvedTestUpdates,
            leafTestLayout: (state.nodes[node.id] ?? node).leafTestLayout,
            testArea: workspace.testArea, recordedTestFiles: node.recordedTests?.files ?? [],
            takenTestPaths: takenTestPaths, acceptanceTestsLocked: node.testsDigest != nil,
            updatableTestAreas: workspace.updatableTestAreas)
    }

    static func newRunID() -> RunID { "run-" + UUID().uuidString.prefix(6).lowercased() }

    /// The claim for an agent run, with the model and reasoning effort it starts with when the team knows them.
    func agentRunStarted(_ run: RunID, _ role: AgentRole, node: NodeState? = nil) async throws -> [EventKind] {
        let state = await ledger.workingState()
        let pin = node.flatMap { state.lineage(of: $0.id).last?.requirementWorkflowPin }
        let settings = if let pin { pin.settings.runSettings(for: role) } else { team.runSettings?(role) }
        let effective = node.map { effectivePolicy(for: $0.id, in: state) } ?? policy
        return [.runStarted(run: run, role: role)]
            + (settings.map { [.agentConfigured(run: run, settings: $0)] } ?? [])
            + (try agentConfiguration(run, role: role, settings: settings, node: node, effective: effective,
                                      pinnedWorkflowFingerprint: pin?.fingerprint))
    }

    /// Records reported usage and fallback settings whether the agent succeeds or fails.
    /// Written directly: a stopped run's record still says what ran and what it cost.
    func recordingFallback<T>(_ node: NodeID?, run: RunID, _ agent: () async throws -> T) async throws -> T {
        try await recordingFallbackSettings(node, run: run, agent).result
    }

    /// `recordingFallback`, also returning the settings the run fell back to (nil: it ran with the ones it started with).
    func recordingFallbackSettings<T>(_ node: NodeID?, run: RunID, _ agent: () async throws -> T) async throws
        -> (result: T, fellBack: AgentRunSettings?) {
        let pinnedSettings: AgentRunSettings?
        if let node {
            let state = await ledger.workingState()
            let pin = state.lineage(of: node).last?.requirementWorkflowPin
            let role = state.runConfiguration(for: run, on: node)?.parts.role
            pinnedSettings = role.flatMap { pin?.settings.runSettings(for: $0) }
        } else {
            pinnedSettings = nil
        }
        let (result, recording) = try await recordingGuardHits(node, run: run, pinnedSettings: pinnedSettings, agent)
        if let settings = recording.fellBack {
            try await ledger.append([LedgerEvent(node: node, by: .reconciler, kind: .agentConfigured(run: run, settings: settings))])
        }
        try await recordExecutedConfiguration(recording, node: node, run: run)
        try await recordAgentUsage(recording.usage, node: node, run: run)
        return (try result.get(), recording.fellBack)
    }

    func recordAgentUsage(_ usage: RunUsage?, node: NodeID?, run: RunID) async throws {
        guard let usage else { return }
        try await ledger.append([LedgerEvent(node: node, by: .reconciler, kind: Self.agentUsageEvent(usage, run: run))])
    }

    static func agentUsageEvent(_ usage: RunUsage, run: RunID) -> EventKind {
        // Preserve the established event for AI-credit-only reports.
        if usage.inputTokens == nil, usage.outputTokens == nil,
           usage.costs.count == 1, let credits = usage.costs[.aiCredits] {
            return .agentCreditsRecorded(run: run, credits: credits)
        } else {
            return .runUsageRecorded(run: run, usage: usage)
        }
    }

    /// Writes each hit even when the guarded operation throws or is cancelled.
    func recordingGuardHits<T>(_ node: NodeID?, run: RunID, pinnedSettings: AgentRunSettings?,
                               _ agent: () async throws -> T) async throws
        -> (result: Result<T, any Error>, recording: AgentRunRecording) {
        let recording = AgentRunRecording(runID: run, runtimeVersion: agentRuntimeVersion, pinnedSettings: pinnedSettings)
        let result: Result<T, any Error>
        do {
            result = .success(try await AgentRunRecording.$current.withValue(recording) { try await agent() })
        } catch {
            result = .failure(error)
        }
        completedActions += recording.activity.map { "\(run): \($0)" }
        try await ledger.append(recording.guardHits.map {
            LedgerEvent(node: node, by: .reconciler, kind: .guardHitRecorded(run: run, hit: $0.hit))
        })
        return (result, recording)
    }
}
