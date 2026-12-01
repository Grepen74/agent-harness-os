import AgentOSCore
import Foundation

/// The harness at work on one real repo: the same reconciler as the simulator, wired to the repo's workspace,
/// its configured checks, a local tracker and the repo's ledger, all stored outside the repo:
///
///     <storage>/ledger.jsonl     the repo's ledger (scans, baselines and all work)
///     <storage>/tracker.json     the local tracker's tickets
///     <storage>/artifacts/       check logs (evidence files)
///     <storage>/worktrees/       one working copy per leaf (see `RepositoryWorkspace`)
public final class RepositorySession: Sendable {
    public let storage: URL
    public let ledger: Ledger
    public let tracker: any TicketBoard
    public let workspace: RepositoryWorkspace
    public let reconciler: Reconciler
    private let catchUp: CatchUpCoordinator

    public init(location: RepositoryLocation, storage: URL, ledger: Ledger, config: RepoConfig, policy: EffectivePolicy,
                team: AgentTeam, checks: (any CheckRunner)? = nil, tracker: (any TicketBoard)? = nil,
                harnessBuild: HarnessBuild = HarnessBuildStamp.current,
                pipelineVariant: String = "relay") throws {
        self.storage = storage
        self.ledger = ledger
        self.tracker = tracker ?? Self.tracker(storage: storage)
        workspace = try RepositoryWorkspace(
            root: location.root, storage: storage, config: config, landingBranch: policy.landingBranch,
            defaultBranch: location.branch, protectedPaths: policy.protectedPaths)
        catchUp = CatchUpCoordinator(workspace: workspace, ledger: ledger, tracker: self.tracker)
        let publication = PullRequestPublicationCoordinator(
            ledger: ledger, tracker: self.tracker.adapter, repository: "", policy: policy,
            transport: PublicationTransport(account: policy.githubAccount),
            git: { [workspace] arguments in try await workspace.git(arguments, in: workspace.root) })
        let copilot = (team.decomposer as? CopilotDecomposer)?.cli
        let runtimeVersion = copilot.map { CopilotRuntimeVersion.read(executable: $0.executable, in: location.root) }
        reconciler = Reconciler(
            ledger: ledger, tracker: self.tracker.adapter, external: NoExternalSystem(), workspace: workspace,
            artifacts: FileArtifactStore(directory: workspace.artifactsDirectory),
            checks: checks ?? CommandCheckRunner(config: config, simulators: SimulatorPool(size: policy.maxParallelAgents)),
            team: team, policy: policy.policy, requirementBranches: workspace,
            acceptanceTestPreflight: SwiftAcceptanceTestPreflight(), publisher: publication,
            pullRequests: publication,
            harnessBuild: harnessBuild,
            agentRuntimeName: copilot == nil ? "unknown" : "copilot",
            agentRuntimeVersion: runtimeVersion,
            effectivePolicyJSON: try RepositoryRunPolicy(policy: policy, config: config).json(),
            pipelineVariant: pipelineVariant)
    }

    private struct PublicationTransport: GitHubTransport {
        let account: String?

        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            guard let executable = GhCLITransport.locate() else {
                throw GitHubError(description: "GitHub CLI not found. Install gh and sign in, then add harness:retry.")
            }
            return try await GhCLITransport(executable: executable, account: account).request(method, path, body: body)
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

    /// Copilot CLI agents restricted by the effective policy: denied tools, protected paths, a model per role.
    public static func copilotTeam(executable: String, policy: EffectivePolicy) -> AgentTeam {
        var team = AgentTeam.copilot(
            CopilotCLI(executable: executable, deniedTools: policy.deniedTools, protectedPaths: policy.protectedPaths),
            models: policy.agentModels, efforts: policy.agentEfforts, timeouts: policy.agentTimeouts)
        func timeout(_ agent: String) -> Duration {
            .seconds(policy.agentTimeouts[agent] ?? EffectivePolicy.defaultAgentTimeouts[agent] ?? 1200)
        }
        let selection = policy.policy.review.reviewer
        if let command = selection.command {
            team.reviewer = CommandReviewer(command: command)
        } else {
            team.reviewer = CopilotReviewer(cli: CopilotCLI(
                executable: executable, model: selection.model, fallbackModels: policy.policy.review.reviewerFallbacks,
                timeout: timeout("reviewer"), deniedTools: policy.deniedTools + ["write", "git"],
                protectedPaths: policy.protectedPaths))
        }
        // Read-only: no file writes and no shell at all, so it can read the worktree it diagnoses but not change
        // it. The CLI's default model.
        let diagnoser = CopilotCLI(
            executable: executable, timeout: timeout("diagnoser"), deniedTools: policy.deniedTools + ["write", "shell"],
            protectedPaths: policy.protectedPaths)
        team.diagnoser = CopilotDiagnoser(cli: diagnoser)
        let agents = team.runSettings
        team.runSettings = { $0 == .diagnoser ? diagnoser.runSettings() : agents?($0) }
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
        var notes: [String] = []
        for node in await ledger.workingState().running {
            guard let active = node.activeRun else { continue }
            var kinds: [EventKind] = [
                .runFinished(run: active.run, outcome: "abandoned: harness restarted")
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
        await reconciler.runRound(waitForAgents: waitForAgents)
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
        await reconciler.retryRequirementCatchUp()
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
