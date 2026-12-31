import AgentOSCore
import Foundation

/// The harness at work on one real repo: the same reconciler as the simulator, wired to the repo's workspace,
/// its configured checks, a local tracker and the repo's ledger, all stored outside the repo:
///
///     <storage>/ledger.jsonl     the repo's ledger (scans, baselines and all work)
///     <storage>/tracker.json     the local tracker's tickets
///     <storage>/artifacts/       check logs (evidence files)
///     <storage>/worktrees/       one working copy per leaf (see `RepositoryWorkspace`)
///     <storage>/harness-id       this Mac's harness, as named in the repo lease (see `RepositoryLease`)
public final class RepositorySession: Sendable {
    public let storage: URL
    public let ledger: Ledger
    public let tracker: any TicketBoard
    public let workspace: RepositoryWorkspace
    public let reconciler: Reconciler
    private let catchUp: CatchUpCoordinator
    /// One harness runs the repo at a time when other Macs read the same tickets; nil when nothing is shared.
    public let lease: RepositoryLease?
    private let leaseProblem = LeaseProblem()

    public init(location: RepositoryLocation, storage: URL, ledger: Ledger, config: RepoConfig, policy: EffectivePolicy,
                team: AgentTeam, checks: (any CheckRunner)? = nil, tracker: (any TicketBoard)? = nil,
                harnessBuild: HarnessBuild = HarnessBuildStamp.current,
                lease: RepositoryLease? = nil,
                benchmark: BenchmarkSessionContext? = nil) throws {
        let policy = try Self.policy(policy, for: benchmark)
        let guardConfiguration = CopilotGuardConfiguration.forHarness(mode: policy.policy.agentGuard, storage: storage)
        var team = team
        // A pinned single-owner requirement can outlive a switch to relay. Keep that role available
        // with the current runtime restrictions, just as the relay roles remain available in single-owner mode.
        if team.owner == nil, let implementer = team.implementer as? RuntimeImplementer {
            team.owner = RuntimeOwner(runtime: implementer.runtime, configuration: implementer.configuration)
            let settings = team.runSettings
            team.runSettings = { role in settings?(role) ?? (role == .owner ? settings?(.implementer) : nil) }
        }
        if let guardConfiguration { team = team.withCopilotGuard(guardConfiguration) }
        self.storage = storage
        self.lease = lease
        self.ledger = ledger
        self.tracker = tracker ?? Self.tracker(storage: storage)
        workspace = try RepositoryWorkspace(
            root: location.root, storage: storage, config: config, landingBranch: policy.landingBranch,
            defaultBranch: location.branch, protectedPaths: policy.protectedPaths)
        catchUp = CatchUpCoordinator(workspace: workspace, ledger: ledger, tracker: self.tracker)
        let gh = GhCLITransport.locate().map { GhCLITransport(executable: $0, account: policy.githubAccount) }
        let authentication = GitHubGitAuthentication(gh: gh)
        let publication = benchmark == nil ? PullRequestPublicationCoordinator(
            ledger: ledger, tracker: self.tracker.adapter, repository: "", policy: policy,
            transport: PublicationTransport(gh: gh),
            git: { [workspace] arguments in try await workspace.git(arguments, in: workspace.root) },
            remoteGit: { [workspace] arguments in
                try await authentication.run(arguments) { try await workspace.git($0, in: workspace.root, environment: $1) }
            }) : nil
        let runtime = team.runtime
        let runtimeVersion = runtime?.version(in: location.root)
        let artifacts = FileArtifactStore(directory: workspace.artifactsDirectory)
        reconciler = Reconciler(
            ledger: ledger, tracker: self.tracker.adapter, external: NoExternalSystem(), workspace: workspace,
            artifacts: artifacts,
            checks: checks ?? CommandCheckRunner(config: config, simulators: SimulatorPool(size: policy.maxParallelAgents)),
            team: team, policy: policy.policy, requirementBranches: workspace,
            acceptanceTestPreflight: SwiftAcceptanceTestPreflight(), publisher: publication, pullRequests: publication,
            harnessBuild: benchmark?.harnessBuild ?? harnessBuild,
            agentRuntimeName: runtime?.name,
            agentRuntimeVersion: runtimeVersion,
            effectivePolicyJSON: try RepositoryRunPolicy(policy: policy, config: config).json(),
            networkByRole: policy.agentNetworkByRole,
            benchmarkPerson: benchmark?.startedBy, budget: benchmark?.budget,
            runner: LocalRunner(id: "local", workspace: workspace, artifacts: artifacts))
    }

    /// A benchmark's pipeline variant decides the pipeline its entries run with, whatever the settings say.
    public static func policy(_ policy: EffectivePolicy, for benchmark: BenchmarkSessionContext?) throws -> EffectivePolicy {
        guard let benchmark else { return policy }
        guard let pipeline = AgentPipeline(rawValue: benchmark.pipelineVariant) else {
            let known = AgentPipeline.allCases.map(\.rawValue).joined(separator: ", ")
            throw BenchmarkInputError("Unknown variant '\(benchmark.pipelineVariant)'. Known variants: \(known).")
        }
        var result = policy
        result.policy.pipeline = pipeline
        return result
    }

    private struct PublicationTransport: GitHubTransport {
        let gh: GhCLITransport?

        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            guard let gh else {
                throw GitHubError(description: "GitHub CLI not found. Install gh and sign in, then add harness:retry.")
            }
            return try await gh.request(method, path, body: body)
        }
    }

    /// The repo's local tracker. Pass one to `init` to keep using it across sessions (e.g. after a policy change).
    public static func tracker(storage: URL) -> LocalTracker {
        LocalTracker(project: "WORK", store: FileTicketStore(fileURL: storage.appending(path: "tracker.json")))
    }

    /// The tracker a scan chose; the local one when that is the choice or GitHub can't be reached.
    public static func tracker(_ choice: TrackerChoice, storage: URL, githubAccount: String?) -> any TicketBoard {
        switch choice {
        case .local:
            return tracker(storage: storage)
        case .githubIssues(let repo, let project):
            guard let gh = GhCLITransport.locate() else { return tracker(storage: storage) }
            return GitHubIssuesTracker(repo: repo, transport: GhCLITransport(executable: gh, account: githubAccount), project: project,
                                       cacheDirectory: storage.appending(path: "github-cache"))
        }
    }

    /// Builds agents for the effective runtime. Readiness reports refused repo values before a session starts.
    public static func agentTeam(executable: String, policy: EffectivePolicy) -> AgentTeam? {
        agentTeam(policy: policy) { _ in executable }
    }

    public static func agentTeam(policy: EffectivePolicy, locate: (String) -> String?) -> AgentTeam? {
        agentTeam(policy: policy, guardStorage: nil, locate: locate)
    }

    public static func agentTeam(policy: EffectivePolicy, guardStorage: URL?,
                                 locate: (String) -> String? = { executable in
                                     switch executable {
                                     case "copilot": CopilotCLI.locate()
                                     case "claude": ClaudeCodeRuntime.locate()
                                     default: nil
                                     }
                                 }) -> AgentTeam? {
        makeAgentTeam(policy: policy, guardStorage: guardStorage, runtime: nil, locate: locate)
    }

    public static func agentTeam(policy: EffectivePolicy, guardStorage: URL?, runtime: any AgentRuntime,
                                 locate: (String) -> String?) -> AgentTeam? {
        makeAgentTeam(policy: policy, guardStorage: guardStorage, runtime: runtime, locate: locate)
    }

    private static func makeAgentTeam(policy: EffectivePolicy, guardStorage: URL?, runtime: (any AgentRuntime)?,
                                      locate: (String) -> String?) -> AgentTeam? {
        switch policy.agentRuntime {
        case "copilot":
            guard let executable = locate("copilot") else { return nil }
            return copilotTeam(executable: executable, policy: policy, runtime: runtime)
        case "claude-code":
            guard let executable = locate("claude") else { return nil }
            return .claudeCode(runtime ?? ClaudeCodeRuntime(executable: executable, guardStorage: guardStorage), policy: policy)
        default:
            return nil
        }
    }

    /// Copilot CLI agents restricted by the effective policy: denied tools, protected paths, a model per role.
    public static func copilotTeam(executable: String, policy: EffectivePolicy) -> AgentTeam {
        copilotTeam(executable: executable, policy: policy, runtime: nil)
    }

    private static func copilotTeam(executable: String, policy: EffectivePolicy, runtime: (any AgentRuntime)?) -> AgentTeam {
        let networkByRole = policy.agentNetworkByRole
        let guardMode = policy.policy.agentGuard
        var team = AgentTeam.copilot(
            CopilotCLI(executable: executable, deniedTools: policy.deniedTools, protectedPaths: policy.protectedPaths),
            models: policy.agentModels, efforts: policy.agentEfforts, timeouts: policy.agentTimeouts,
            pipeline: policy.policy.pipeline, runtime: runtime, guardMode: guardMode, networkByRole: networkByRole)
        func timeout(_ agent: String) -> Duration {
            .seconds(policy.agentTimeouts[agent] ?? EffectivePolicy.defaultAgentTimeouts[agent] ?? 1200)
        }
        let selection = policy.policy.review.reviewer
        let reviewerCLI: CopilotCLI?
        if let command = selection.command {
            team.reviewer = CommandReviewer(command: command)
            reviewerCLI = nil
        } else {
            var fallbacks = policy.policy.review.reviewerFallbacks
            // With the current CLI default selected, only a pinned model needs this fallback.
            if selection.model == nil, fallbacks.isEmpty { fallbacks = [nil] }
            let cli = CopilotCLI(
                executable: executable, model: selection.model, fallbackModels: fallbacks,
                timeout: timeout("reviewer"), deniedTools: policy.deniedTools + ["write", "git"],
                protectedPaths: policy.protectedPaths)
            team.reviewer = RuntimeReviewer(cli: cli, runtime: runtime, guardMode: guardMode, networkByRole: networkByRole)
            reviewerCLI = cli
        }
        // Read-only: no file writes and no shell at all, so it can read the worktree it diagnoses but not change
        // it. The CLI's default model.
        let diagnoser = CopilotCLI(
            executable: executable, timeout: timeout("diagnoser"), deniedTools: policy.deniedTools + ["write", "shell"],
            protectedPaths: policy.protectedPaths)
        team.diagnoser = RuntimeDiagnoser(cli: diagnoser, runtime: runtime, guardMode: guardMode, networkByRole: networkByRole)
        let agents = team.runSettings
        team.runSettings = { role in
            switch role {
            case .reviewer: reviewerCLI?.runSettings()
            case .diagnoser: diagnoser.runSettings()
            default: agents?(role)
            }
        }
        return team
    }

    /// Why agents may not start on this repo yet: every blocker from the readiness scan (which includes the
    /// config, the policy and the baseline on the current commit).
    public static func blockers(_ scan: ReadinessScan) -> [String] {
        scan.findings.filter { $0.severity == .blocker }.map(\.title)
    }

    /// Whether running the baseline could be all agents need: the baseline's are the only blockers, and it is
    /// missing or was run on another commit. A baseline that fails on the current commit needs a person.
    public static func onlyBaselineBlocks(_ scan: ReadinessScan, baseline: Baseline?) -> Bool {
        let blockers = scan.findings.filter { $0.severity == .blocker }
        guard !blockers.isEmpty, blockers.allSatisfy({ $0.check == "baseline" }) else { return false }
        return baseline == nil || baseline?.commit != scan.commit
    }

    /// Ledger-only recovery, before readiness checks can prevent a repository session from starting.
    public static func recoverInterruptedRuns(in ledger: Ledger) async throws -> [String] {
        var notes = try await ledger.recoverAuxiliaryAgentRuns(includingPreviews: true).map { "Reclaimed \($0) after restart" }
        let state = await ledger.workingState()
        for node in state.running {
            guard let active = node.activeRun else { continue }
            let outcome = state.jobExecutions(for: active.run).isEmpty ? "abandoned: harness restarted" : Ledger.expiredLocalClaim
            var kinds: [EventKind] = [
                .runFinished(run: active.run, outcome: outcome)
            ]
            if node.phase == .building { kinds.append(.phaseChanged(to: .ready)) }
            do {
                try await ledger.append(kinds.map { LedgerEvent(node: node.id, by: .reconciler, kind: $0) },
                                        expecting: [node.id: node.version])
                notes.append("Reclaimed \(node.displayName) from \(active.run) after restart")
            } catch LedgerError.conflict {
                continue
            }
        }
        return notes
    }

    /// One reconciler round. It doesn't wait for the agents it starts: they keep running across rounds.
    @discardableResult
    public func step() async -> RoundReport {
        await step(waitForAgents: false)
    }

    /// One reconciler round; with waiting, it returns once the agents it started have finished.
    @discardableResult
    public func step(waitForAgents: Bool) async -> RoundReport {
        if let blocked = await leaseBlocks() { return blocked }
        return await reconciler.runRound(waitForAgents: waitForAgents)
    }

    /// Why this harness may not work on the repo now: another harness holds the lease (Run stops), or it can't be
    /// read (the round is skipped, said once).
    private func leaseBlocks() async -> RoundReport? {
        guard let lease else { return nil }
        switch await lease.hold() {
        case .held:
            await leaseProblem.set(nil)
            return nil
        case .heldElsewhere(let holder, let renewed):
            await leaseProblem.set(nil, elsewhere: holder)
            return RoundReport(safeStop: Self.heldElsewhere(holder, renewed: renewed))
        case .unknown(let reason):
            let new = await leaseProblem.set(reason)
            var report = RoundReport(actions: new ? ["⚠️ Couldn't check which harness runs this repo, so nothing was " +
                "done: \(reason). Trying again next round."] : [],
                hasRunningAgents: !(await reconciler.busyNodes).isEmpty)
            report.retryDue = Date()   // Not idle: `runUntilIdle` keeps trying too.
            return report
        }
    }

    public static func heldElsewhere(_ holder: RepositoryLease.Holder, renewed: Date) -> String {
        "The harness on \(holder.machine) runs this repo (it renewed its lease at " +
            "\(renewed.formatted(date: .omitted, time: .shortened))). One harness runs a repo at a time: " +
            "take over Run only if that Mac no longer does."
    }

    /// The harness on another Mac that held the lease at the latest round, if one did.
    public func runHeldElsewhere() async -> RepositoryLease.Holder? {
        await leaseProblem.elsewhere
    }

    /// A person takes the repo over from the harness on another Mac, which stops at its next lease renewal.
    public func takeOverLease() async throws {
        try await lease?.takeOver()
        await leaseProblem.set(nil)
    }

    /// Nothing runs here any more (Run off, agents done, or closing): another Mac's harness may run the repo.
    public func becameIdle() async {
        await lease?.release()
    }

    public func catchUpStatus() async -> CatchUpStatus {
        await catchUp.status()
    }

    public func catchUpStatus(for requirement: String) async -> CatchUpStatus {
        await catchUp.status(for: requirement)
    }

    public func catchUpConflictDiff() async throws -> String {
        try await catchUp.conflictDiff()
    }

    public func catchUpConflictDiff(for requirement: String) async throws -> String {
        try await catchUp.conflictDiff(for: requirement)
    }

    public func openCatchUpInTerminal() async throws -> URL {
        try await catchUp.openInTerminal()
    }

    public func openCatchUpInTerminal(for requirement: String) async throws -> URL {
        try await catchUp.openInTerminal(for: requirement)
    }

    @discardableResult
    public func retryCatchUp() async -> RoundReport {
        if let blocked = await leaseBlocks() { return blocked }
        return await reconciler.retryRequirementCatchUp()
    }

    /// Rounds that don't wait for the agents they start, until nothing more happens without a human (or `maxRounds`
    /// is reached). A round with no new actions while agents are running, or while an escalation waits to try again
    /// by itself, isn't idle: the next round follows after `pause`.
    @discardableResult
    public func runUntilIdle(maxRounds: Int = 50, pause: Duration = .milliseconds(100),
                             onRound: (@Sendable (RoundReport) -> Void)? = nil) async -> [RoundReport] {
        var reports: [RoundReport] = []
        for round in 0..<maxRounds {
            let report = await step()
            reports.append(report)
            onRound?(report)
            // An escalation that tries again by itself later keeps the loop going until it does.
            if report.isIdle && report.retryDue == nil || report.safeStop != nil { break }
            if report.actions.isEmpty, round < maxRounds - 1 { try? await Task.sleep(for: pause) }
        }
        return reports
    }

    /// Rounds that each wait for the agents they start, until nothing more happens without a human (or `maxRounds`
    /// is reached): unlike `runUntilIdle`, all started work has finished when this returns.
    @discardableResult
    public func runUntilFinished(maxRounds: Int = 50) async -> [RoundReport] {
        var reports: [RoundReport] = []
        for _ in 0..<maxRounds {
            let report = await step(waitForAgents: true)
            reports.append(report)
            if report.isIdle || report.safeStop != nil { break }
        }
        return reports
    }
}

/// The last lease problem reported, so it's said once rather than every round.
private actor LeaseProblem {
    private var reason: String?
    private(set) var elsewhere: RepositoryLease.Holder?

    /// Whether `reason` is new.
    @discardableResult
    func set(_ new: String?, elsewhere holder: RepositoryLease.Holder? = nil) -> Bool {
        defer {
            reason = new
            elsewhere = holder
        }
        return new != nil && new != reason
    }
}
