import Foundation

public struct RoundReport: Sendable {
    public var actions: [String] = []
    /// Set when the reconciler refused to act (e.g. the ledger failed its integrity check).
    public var safeStop: String?
    public var hasRunningAgents = false
    /// When the earliest escalation an infrastructure problem caused tries again by itself; until then, a loop that
    /// stops on `isIdle` would never get to it.
    public var retryDue: Date?
    public var isIdle: Bool { actions.isEmpty && !hasRunningAgents }

    public init(actions: [String] = [], safeStop: String? = nil, hasRunningAgents: Bool = false) {
        self.actions = actions
        self.safeStop = safeStop
        self.hasRunningAgents = hasRunningAgents
    }
}

/// The harness loop (doc 07). Each round: look at what should be true and what is proven, take the
/// next small step per node, record it. No AI in here: every decision is a plain, testable rule.
///
/// Simplifications vs. production (doc 07):
/// - Up to `policy.maxParallelAgents` nodes take their step at the same time, each on its own branch and
///   working copy; landing is one at a time. Production hands steps to agents on many machines.
/// - It runs when asked (Step / Run in the app); production is an always-on service woken by events
///   plus a regular full check, with one leader per system and fencing tokens.
/// - Claims don't time out while running; after a restart, unfinished runs are treated as expired.
public actor Reconciler {
    let ledger: Ledger
    let tracker: any TrackerAdapter
    let external: any ExternalDependencySource
    let workspace: any Workspace
    let runner: any Runner
    let requirementBranches: (any RequirementBranchRepository)?
    var isCatchingUpRequirements = false
    let artifacts: any ArtifactStore
    let checks: any CheckRunner
    let publisher: (any RequirementPublisher)?
    let pullRequests: (any RequirementPullRequestService)?
    var isObservingPullRequests = false
    var isVerifyingRequirements = false
    let acceptanceTestPreflight: any AcceptanceTestPreflight
    let ownerAcceptanceTestPreflight: any AcceptanceTestPreflight
    public nonisolated let policy: Policy
    let harnessBuild: HarnessBuild
    let agentRuntimeName: String
    let agentRuntimeVersion: String
    let effectivePolicyJSON: String?
    let agentEnvironmentAllowlist: [String]?
    let benchmarkPerson: String?
    let runBudget: RunBudget?
    public private(set) var team: AgentTeam
    /// Watched intervals, including finished intervals still needed by an overlapping watch.
    var agentRuns: [RunID: AgentRunSpan] = [:]
    var clock = 0
    var tasks: [NodeID: Task<String?, Never>] = [:]
    /// Nodes with a step reserved or running, including steps that haven't recorded their claim yet.
    public var busyNodes: Set<NodeID> { Set(tasks.keys).union(landingBatchNodes) }
    var landingBatchNodes: Set<NodeID> = []
    var completedActions: [String] = []
    var ownedRuns: [NodeID: RunID] = [:]
    var stopReasons: [RunID: String] = [:]
    /// Previews running in the background, by ticket. Each takes one of the `maxParallelAgents` slots.
    var previewRuns: [String: (run: RunID, task: Task<Void, Never>)] = [:]
    var previewStops: [RunID: String] = [:]
    private(set) var shutdownReason: String?
    /// Agent slots taken: node steps (reserved or running) and previews.
    var slotsInUse: Int { tasks.count + previewRuns.count + lessonRuns.count }
    var lessonRuns: [RunID: LessonRun] = [:]
    var lifecycleFailure: String?
    /// Set while a round works through the landing queue; another round meanwhile skips landing.
    private var isLanding = false
    /// Above zero while a landing check or a final verification is rerun and diagnosed with no other work on the
    /// machine: no step or preview starts, so the load that made tests fail the first time is gone.
    var quietLandings = 0
    /// Work in `waitForOtherWork`. Such waits skip each other, so a landing and a final verification never wait for
    /// each other; whichever stops waiting first is waited for by the rest.
    var quietWaits: Set<NodeID> = []
    /// Nodes waiting in landing until the workspace lets the landing branch move (`Workspace.whyLandingMustWait`).
    var landingWaits: Set<NodeID> = []
    /// Per requirement, other requirements' proven work found on its branch (or on `main`, before it has one).
    /// Work there that depends on other proven work not (yet) found waits. Refreshed every round.
    var dependenciesThere: [NodeID: Set<NodeID>] = [:]
    /// Landed commits a requirement's starting point was found to have, as "requirement commit": they stay there.
    var dependencyCommitsThere: Set<String> = []
    /// Awaited after a node step is reserved and before it runs or records its claim (a test seam).
    private let beforeStep: (@Sendable (NodeID) async -> Void)?
    /// The time, for waits measured in minutes (a test seam).
    let now: @Sendable () -> Date

    public init(ledger: Ledger, tracker: any TrackerAdapter, external: any ExternalDependencySource,
                workspace: any Workspace, artifacts: any ArtifactStore, checks: any CheckRunner, team: AgentTeam,
                policy: Policy? = nil,
                requirementBranches: (any RequirementBranchRepository)? = nil,
                acceptanceTestPreflight: any AcceptanceTestPreflight = SkippedAcceptanceTestPreflight(),
                ownerAcceptanceTestPreflight: (any AcceptanceTestPreflight)? = nil,
                beforeStep: (@Sendable (NodeID) async -> Void)? = nil,
                now: @escaping @Sendable () -> Date = { Date() },
                publisher: (any RequirementPublisher)? = nil,
                pullRequests: (any RequirementPullRequestService)? = nil,
                harnessBuild: HarnessBuild? = nil,
                agentRuntimeName: String? = nil,
                agentRuntimeVersion: String? = nil,
                effectivePolicyJSON: String? = nil,
                benchmarkPerson: String? = nil,
                aiCreditBudget: Double? = nil,
                budget: RunBudget? = nil,
                runner: (any Runner)? = nil,
                agentEnvironmentAllowlist: [String]? = nil) {
        self.harnessBuild = harnessBuild ?? HarnessBuild(commit: nil, modified: false)
        self.agentRuntimeName = agentRuntimeName ?? "unknown"
        self.agentRuntimeVersion = agentRuntimeVersion ?? "unknown"
        self.effectivePolicyJSON = effectivePolicyJSON
        self.agentEnvironmentAllowlist = agentEnvironmentAllowlist
        self.benchmarkPerson = benchmarkPerson
        self.runBudget = budget ?? aiCreditBudget.map { RunBudget(amount: $0, unit: .aiCredits) }
        self.beforeStep = beforeStep
        self.now = now
        self.ledger = ledger
        self.artifacts = artifacts
        self.tracker = tracker
        self.external = external
        self.workspace = workspace
        self.runner = runner ?? InProcessAgentRunner(id: "local", head: { try await workspace.agentCheckoutHead(in: $0) })
        self.requirementBranches = requirementBranches
        self.checks = checks
        self.pullRequests = pullRequests
        self.publisher = publisher ?? pullRequests.map {
            ServiceRequirementPublisher(ledger: ledger, tracker: tracker, service: $0)
        }
        self.acceptanceTestPreflight = acceptanceTestPreflight
        self.ownerAcceptanceTestPreflight = ownerAcceptanceTestPreflight ?? acceptanceTestPreflight
        self.team = team
        // An explicitly supplied service opts in unless the caller supplies a policy.
        self.policy = policy ?? Policy(pullRequests: pullRequests != nil)
    }

    public func setTeam(_ team: AgentTeam) { self.team = team }

    /// Stops only this exact claim, and returns after its task and process cleanup have finished.
    public func stopRun(_ run: RunID, by person: String) async throws {
        if let lesson = lessonRuns[run] {
            lesson.cancel()
            await lesson.wait()
            if await ledger.workingState().jobHistory.unfinishedRuns.contains(run) {
                throw AgentFailure("Couldn't record the stop of \(run)")
            }
            return
        }
        let state = await ledger.workingState()
        let owner: RunID
        if state.jobHistory.unfinishedRuns.contains(run) {
            owner = state.jobExecutions(for: run).first?.job.parentRun ?? run
        } else {
            owner = run
        }
        if let preview = previewRuns.values.first(where: { $0.run == owner }) {
            if previewStops[owner] == nil { previewStops[owner] = "stopped by \(person)" }
            preview.task.cancel()
            await preview.task.value
            if await ledger.workingState().jobHistory.unfinishedRuns.contains(run) {
                throw AgentFailure(lifecycleFailure ?? "Couldn't record the stop of \(run)")
            }
            return
        }
        guard let node = state.running.first(where: { $0.activeRun?.run == owner }),
              ownedRuns[node.id] == owner,
              let task = tasks[node.id] ?? (landingBatchNodes.contains(node.id) ? landingBatchNodes.compactMap { tasks[$0] }.first : nil)
        else { return }
        if stopReasons[owner] == nil { stopReasons[owner] = "stopped by \(person)" }
        task.cancel()
        _ = await task.value
        let finished = await ledger.workingState()
        if finished.nodes[node.id]?.activeRun?.run == owner || finished.jobHistory.unfinishedRuns.contains(run) {
            throw AgentFailure(lifecycleFailure ?? "Couldn't record the stop of \(run)")
        }
    }

    /// Prevents new work and drains every owned task, including its durable finish.
    public func shutdown(reason: String) async {
        if shutdownReason == nil { shutdownReason = reason }
        let pending = Array(tasks.values)
        let previews = previewRuns.values.map(\.task)
        let lessons = Array(lessonRuns.values)
        for task in pending { task.cancel() }
        for task in previews { task.cancel() }
        for lesson in lessons { lesson.cancel() }
        for task in pending { _ = await task.value }
        for task in previews { await task.value }
        for lesson in lessons { await lesson.wait() }
    }

    // MARK: The loop

    /// One round that doesn't wait for the node steps it starts: they keep running across rounds, and each
    /// finished step's action is reported once, by the next round to return.
    public func runRound() async -> RoundReport {
        await runRound(waitForAgents: false)
    }

    /// With waiting, the round first waits for steps from earlier rounds, then for every step it starts
    /// (the simulator's Step and tests that expect each round to finish its work).
    public func runRound(waitForAgents: Bool) async -> RoundReport {
        let report = await playRound(waitForAgents: waitForAgents)
        await recordSafeStop(report.safeStop)
        return report
    }

    /// A safe stop turns Run off. The ledger keeps its reason, so it's still there after the app's activity
    /// list is gone, until a later round runs without stopping.
    private func recordSafeStop(_ reason: String?) async {
        guard shutdownReason == nil, !Task.isCancelled,
              reason != (await ledger.workingState()).safeStop else { return }
        // A broken chain takes no more records; the round reports its stop anyway.
        guard await ledger.verifyIncrementally().problem == nil else { return }
        _ = try? await ledger.append([LedgerEvent(node: nil, by: .reconciler, kind: .safeStopChanged(reason: reason))])
    }

    /// The safe stop for a failed chain check, also shown before any round when the ledger loads broken.
    public nonisolated static func integritySafeStop(_ problem: ChainReport.Problem) -> String {
        "Ledger integrity check failed at #\(problem.position): \(problem.reason). " +
            "Safe stop: nothing will happen until a human investigates."
    }

    private func playRound(waitForAgents: Bool) async -> RoundReport {
        var report = RoundReport()
        guard shutdownReason == nil, !Task.isCancelled else { return finish(report) }
        guard !isVerifyingRequirements, !isObservingPullRequests else { return finish(report) }
        let chain = await ledger.verifyIncrementally()
        if let problem = chain.problem {
            report.safeStop = Self.integritySafeStop(problem)
            return finish(report)
        }
        do { try await workspace.prepare() } catch {
            report.safeStop = "Workspace repository unavailable: \(error)"
            return finish(report)
        }
        guard shutdownReason == nil, !Task.isCancelled else { return finish(report) }

        do {
            try await refreshMainReference()
        } catch {
            report.safeStop = "Couldn't refresh the default branch: \(error). Check origin access, then run again."
            return finish(report)
        }
        do {
            try await observeRequirementPullRequests(&report)
        } catch {
            report.safeStop = "Couldn't read requirement pull requests: \(error). Check GitHub access, then run again."
            return finish(report)
        }
        do {
            try await tracker.connectLedger(ledger)
        } catch {
            report.safeStop = "Couldn't restore tracker observations: \(error). Check the ledger, then run again."
            return finish(report)
        }
        let signals = await tracker.pendingSignals()
        do {
            try await observeIgnoredComments(signals: signals)
        } catch {
            report.safeStop = "Couldn't record ignored comments: \(error). Check the tracker and ledger, then run again."
            return finish(report)
        }
        do {
            try await tightenRunningWorkflows(&report)
        } catch {
            report.safeStop = "Couldn't record stricter workflow settings: \(error). Check the ledger, then run again."
            return finish(report)
        }
        await intakeSignals(&report, waitingForPreviews: waitForAgents, signals: signals)
        await refreshDependenciesThere()
        await intakeExternal(&report)

        do {
            guard !isCatchingUpRequirements else { return finish(report) }
            isCatchingUpRequirements = true
            do {
                try await pinStartedRequirements(&report)
                try await restoreRequirementBranches()
                try await reconcileRequirementBranches(&report)
            } catch {
                isCatchingUpRequirements = false
                throw error
            }
            isCatchingUpRequirements = false
            let retries = try await retryInfrastructureProblems(in: await ledger.workingState())
            report.actions += retries.actions
            report.retryDue = retries.nextDue
            if waitForAgents {
                await self.waitForAgents()
                try await advanceAll(&report)
            } else {
                try await scheduleAvailableSteps(in: await ledger.workingState())
            }

            // Landing is serial, takes an agent slot, and never lands a reserved or running step.
            if !isLanding {
                isLanding = true
                defer { isLanding = false }
                try await drainLandingQueue(&report)
                isLanding = false
                if !waitForAgents { try await scheduleAvailableSteps(in: await ledger.workingState()) }
            }
            try await clearObsoleteOverlapHolds()
            try await verifyCompletedRequirements(&report)
            if policy.pullRequests {
                try await publisher?.reconcileVerificationStatuses()
            }
        } catch {
            report.safeStop = "Couldn't reconcile work: \(error). Check the workspace and ledger, then run again."
        }

        await projectStatuses()
        return finish(report)
    }

    /// Every return path reports the steps that finished since the last report, once.
    private func finish(_ report: RoundReport) -> RoundReport {
        var report = report
        report.actions += completedActions
        completedActions.removeAll()
        report.hasRunningAgents = slotsInUse > 0 || isVerifyingRequirements
        if report.safeStop == nil { report.safeStop = lifecycleFailure }
        return report
    }

    /// Drains owned steps and previews through their final fingerprint comparisons and durable effects.
    /// Waiting never schedules another step, and leaves finished steps' actions for the next round's report.
    public func waitForAgents() async {
        while slotsInUse > 0 {
            let pending = Array(tasks.values)
            for task in pending { _ = await task.value }
            for preview in Array(previewRuns.values) { await preview.task.value }
            for lesson in Array(lessonRuns.values) { await lesson.wait() }
        }
    }

    /// Like `waitForAgents()`, for the given nodes' steps only.
    public func waitForAgents(for nodes: Set<NodeID>) async {
        while let task = tasks.first(where: {
            nodes.contains($0.key) || (!nodes.isDisjoint(with: landingBatchNodes) && landingBatchNodes.contains($0.key))
        })?.value {
            _ = await task.value
        }
    }

    /// After a restart: runs that were started but never finished are treated as expired claims.
    public func recoverAfterRestart() async -> [String] {
        var notes: [String] = []
        let live = Set(ownedRuns.values).union(previewRuns.values.map(\.run)).union(lessonRuns.keys)
        do {
            notes += try await ledger.recoverAuxiliaryAgentRuns(excluding: live).map { "Reclaimed \($0)" }
        } catch {
            notes.append("Couldn't reclaim auxiliary claims: \(error)")
        }
        var previews = RoundReport()
        await reclaimInterruptedPreviews(&previews)
        notes += previews.actions
        for node in await ledger.workingState().nodes.values {
            guard let active = node.activeRun, !live.contains(active.run) else { continue }
            var kinds: [EventKind] = [.runFinished(run: active.run, outcome: Ledger.expiredLocalClaim)]
            switch node.phase {
            case .building: kinds.append(.phaseChanged(to: .ready))
            case .landing: try? await workspace.abortRebase(workspace.worktree(for: node.id)) // may have died mid-rebase
            default: break
            }
            do {
                try await write(node.id, by: .reconciler, kinds, expecting: node.version)
                notes.append("Reclaimed \(node.displayName) from \(active.run)")
            } catch {
                notes.append("Couldn't reclaim \(node.displayName) from \(active.run): \(error)")
            }
        }
        return notes
    }

    // MARK: Controllers: one step per node per round

    /// One step per node, up to `maxParallelAgents` nodes at a time. The steps interleave only while they wait
    /// (for an agent, a check, git): each node has its own branch and working copy, and every claim is a
    /// compare-and-swap on the node's version. Actions are reported in node order, whatever finished first.
    private func advanceAll(_ report: inout RoundReport) async throws {
        let state = await ledger.workingState()
        let order = state.creationOrder.filter { id in
            guard let parent = state.nodes[id]?.spec.parent else { return true }
            return state.nodes[parent]?.phase == .split
        }
        var started = Set<NodeID>()
        var actions: [NodeID: String] = [:]
        try await withThrowingTaskGroup(of: (NodeID, String?).self) { group in
            var running = 0
            while true {
                let state = await ledger.workingState()
                for (id, task) in try await scheduleAvailableSteps(in: state, order: order, excluding: started,
                                                       reportCompletion: false) {
                    started.insert(id)
                    group.addTask { (id, await task.value) }
                    running += 1
                }
                guard running > 0, let (finished, action) = try await group.next() else { break }
                running -= 1
                if let action { actions[finished] = action }
            }
        }
        report.actions += order.compactMap { actions[$0] }
    }

    /// Fills free slots in creation order. Slots count steps from earlier rounds that are still running, and
    /// steps reserved but not yet claimed, so a node never gets a second step. While a node waits to land and
    /// no landing is under way, one slot stays free for it, so new work can't starve the landing queue.
    @discardableResult
    private func scheduleAvailableSteps(in state: WorkingState, order: [NodeID]? = nil, excluding: Set<NodeID> = [],
                                        reportCompletion: Bool = true) async throws -> [(NodeID, Task<String?, Never>)] {
        guard quietLandings == 0, !isCatchingUpRequirements else { return [] }
        let budgetReached = runBudgetReached(in: state)
        let waitingToLand = !budgetReached && !isLanding && state.landingQueue.contains {
            tasks[$0.id] == nil && !$0.awaitingHumanReview && !landingWaits.contains($0.id)
        }
        let limit = max(1, policy.maxParallelAgents) - (waitingToLand ? 1 : 0)
        var started: [(NodeID, Task<String?, Never>)] = []
        for id in order ?? state.creationOrder {
            guard shutdownReason == nil, !Task.isCancelled else { break }
            guard !excluding.contains(id), tasks[id] == nil, let node = state.nodes[id],
                  canAdvance(node, in: state), !budgetReached || advancesWithoutRun(node, in: state) else { continue }
            let hold = overlapHold(for: node, in: state)
            // Updating the hold awaits, so a landing may have asked for quiet meanwhile.
            guard try await updateOverlapHold(node, to: hold, in: state), hold == nil, quietLandings == 0,
                  tasks[id] == nil, slotsInUse < limit, shutdownReason == nil, !Task.isCancelled else { continue }
            try await prepareRequirementBranch(forStarting: node, in: state)
            guard quietLandings == 0, !isCatchingUpRequirements, tasks[id] == nil, slotsInUse < limit,
                  shutdownReason == nil, !Task.isCancelled else { continue }
            started.append((id, startStep(id, reportCompletion: reportCompletion)))
        }
        return started
    }

    @discardableResult
    private func startStep(_ id: NodeID, landing: Bool = false,
                           reportCompletion: Bool = false) -> Task<String?, Never> {
        let task = Task {
            if !landing, let beforeStep = self.beforeStep { await beforeStep(id) }
            let result = await self.performStep(id, landing: landing)
            if reportCompletion, let result { self.completedActions.append(result) }
            self.tasks[id] = nil
            return result
        }
        tasks[id] = task
        return task
    }

    func step(_ id: NodeID, landing: Bool = false) async -> String? {
        guard shutdownReason == nil, !Task.isCancelled, tasks[id] == nil else { return nil }
        return await startStep(id, landing: landing).value
    }

    private func performStep(_ id: NodeID, landing: Bool) async -> String? {
        // A reserved step that hasn't claimed anything yet simply doesn't start once stopping has begun.
        guard shutdownReason == nil, !Task.isCancelled else { return nil }
        let state = await ledger.workingState()
        guard let node = state.nodes[id] else { return nil }
        var result: String?
        var failure: String?
        do {
            try Task.checkCancellation()
            guard shutdownReason == nil else { return nil }
            if landing {
                guard node.phase == .landing, node.activeRun == nil, node.flags[.escalated] == nil,
                      !node.awaitingHumanReview, !requirementIsHeld(node, in: state) else { return nil }
                result = try await land(node)
            } else {
                result = try await advance(node, in: state)
            }
        } catch is Ledger.RunBudgetReached {
            return nil
        } catch LedgerError.conflict {
            failure = "ledger changed during the run"
        } catch let problem as WorkspaceProblem {
            failure = problem.outcome
            result = "⚠️ \(node.displayName): \(problem)"
        } catch {
            failure = "\(error)"
            result = "⚠️ \(node.displayName): \(error)"
        }
        // This is the single safety net for every post-start exit, including workspace failures.
        // Write directly: the operation's task may be cancelled, but its finish must still persist.
        let ownedRun = ownedRuns[id]
        defer {
            ownedRuns[id] = nil
            if let ownedRun { stopReasons[ownedRun] = nil }
        }
        if let current = await ledger.workingState().nodes[id], let active = current.activeRun, active.run == ownedRun {
            let stopped = stopReasons[active.run] ?? shutdownReason.map { "stopped: \($0)" }
                ?? (Task.isCancelled ? "stopped: task cancelled" : nil)
            let failed = failure.map { WorkspaceProblem.isOutcome($0) ? $0 : "failed: \($0)" }
            let outcome = stopped ?? failed ?? "failed: task ended without recording a finish"
            let reason = WorkspaceProblem.isOutcome(outcome) ? workspaceProblemReason(outcome)
                : "\(outcome). Check the run, then add harness:retry."
            var kinds: [EventKind] = [.runFinished(run: active.run, outcome: outcome)]
            // Already escalated (a diagnosis run, say): its reason stays.
            let escalate = current.flags[.escalated] == nil
            if escalate { kinds.append(.flagSet(.escalated, reason: reason)) }
            if current.phase == .building { kinds.append(.phaseChanged(to: .ready)) }
            do {
                try await ledger.append(kinds.map { LedgerEvent(node: id, by: .reconciler, kind: $0) })
                if escalate { await tracker.comment(on: current.ticket, reason) }
                await projectStatus(of: id)
            } catch {
                lifecycleFailure = "Couldn't finish \(active.run): \(error)"
                result = lifecycleFailure
            }
        }
        return result
    }

    func pipeline(for node: NodeState?, in state: WorkingState) -> LeafPipeline {
        let effective = node.map { effectivePolicy(for: $0.id, in: state) } ?? policy
        return pipeline(for: node, using: effective)
    }

    func pipeline(for node: NodeState?, using effective: Policy) -> LeafPipeline {
        pipeline(forTier: node?.spec.kind == .leaf ? node?.effectiveLeafTier : nil, using: effective)
    }

    func pipeline(forTier tier: LeafTier?, using effective: Policy) -> LeafPipeline {
        // A benchmark deliberately selects a single pipeline variant for the whole session.
        effective.pipeline(for: benchmarkPerson == nil ? tier : nil)
    }

    func canAdvance(_ node: NodeState, in state: WorkingState) -> Bool {
        guard !requirementIsHeld(node, in: state) else { return false }
        if node.spec.kind == .leaf, pipeline(for: node, in: state) == .singleOwner, !state.hasGate(.build, at: node.id) {
            return false
        }
        if wantsDiagnosis(node) { return true }
        guard node.flags[.escalated] == nil, node.flags[.needsInput] == nil, node.activeRun == nil,
              !node.ticketClosed else { return false }
        // The parent was replanned: its children wait for its new breakdown.
        if let parent = node.spec.parent.flatMap({ state.nodes[$0] }), parent.phase != .split { return false }

        switch (node.spec.kind, node.phase) {
        case (.composite, .specified):
            return state.hasGate(.breakdown, at: node.id)
        case (.composite, .split):
            let children = node.children.compactMap { state.nodes[$0] }
            return !children.isEmpty && children.allSatisfy { $0.phase == .proven }
        case (.leaf, .specified):
            if pipeline(for: node, in: state) == .singleOwner {
                return canBuildLeaf(node, in: state)
            }
            return !state.isWaitingForIntegrationSiblings(node) &&
                (state.hasGate(.breakdown, at: node.id) || state.hasGate(.build, at: node.id))
        case (.leaf, .ready):
            return canBuildLeaf(node, in: state)
        case (.leaf, .checking):
            return true
        default:
            return false
        }
    }

    private func canBuildLeaf(_ node: NodeState, in state: WorkingState) -> Bool {
        !state.isWaitingForIntegrationSiblings(node) && state.hasGate(.build, at: node.id) &&
            (node.flags[.blocked] == nil || unresolvedDependencies(of: node, in: state).isEmpty)
    }

    func runBudgetReached(in state: WorkingState) -> Bool {
        runBudget?.isReached(in: state) == true
    }

    /// Steps that only record state, so they still run once the budget is reached.
    private func advancesWithoutRun(_ node: NodeState, in state: WorkingState) -> Bool {
        guard !wantsDiagnosis(node) else { return false }
        switch (node.spec.kind, node.phase) {
        case (.composite, .split): return true
        case (.leaf, .ready): return !unresolvedDependencies(of: node, in: state).isEmpty
        // A single-owner leaf builds straight from `specified`, so it is blocked there without a run.
        case (.leaf, .specified) where pipeline(for: node, in: state) == .singleOwner:
            return !unresolvedDependencies(of: node, in: state).isEmpty
        default: return false
        }
    }

    private func advance(_ node: NodeState, in state: WorkingState) async throws -> String? {
        guard canAdvance(node, in: state) else { return nil }
        if wantsDiagnosis(node) { return try await diagnose(node) }

        switch (node.spec.kind, node.phase) {
        case (.composite, .specified):
            return try await breakDown(node, in: state)

        case (.composite, .split):
            let branch = await requirementBranch(for: node.id)
            try await write(node.id, by: .reconciler, [.phaseChanged(to: .proven)], expecting: node.version)
            await tracker.comment(on: node.ticket, "✅ Proven: every child has landed with all tests passing on \(branch).")
            await tracker.comment(on: node.ticket, costComment(for: node, in: state))
            return "\(node.displayName) proven (all children proven)"

        case (.leaf, .specified) where pipeline(for: node, in: state) == .relay:
            if let stopped = try await stopForRunBudget(node) { return stopped }
            return try await authorTests(node)

        case (.leaf, .specified), (.leaf, .ready):
            let missing = unresolvedDependencies(of: node, in: state)
            guard missing.isEmpty else {
                guard node.flags[.blocked] == nil else { return nil }
                let reason = "Waiting for \(missing.joined(separator: ", "))"
                try await write(node.id, by: .reconciler, [.flagSet(.blocked, reason: reason)], expecting: node.version)
                await tracker.comment(on: node.ticket, "⏸ Blocked: \(reason).")
                return "\(node.displayName) blocked"
            }
            if let stopped = try await stopForRunBudget(node) { return stopped }
            if pipeline(for: node, in: state) == .singleOwner { return try await buildAsOwner(node) }
            return try await build(node)

        case (.leaf, .checking):
            return try await preCheck(node)

        default:
            return nil // `landing` is handled by the landing queue.
        }
    }

}
