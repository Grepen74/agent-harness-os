import AgentOSCore
import Foundation

public struct BenchmarkEnvironment: Sendable {
    let applicationSupportDirectory: URL
    let git: @Sendable ([String], URL) async throws -> String

    public init(applicationSupportDirectory: URL,
                git: @escaping @Sendable ([String], URL) async throws -> String,
                trackerTransport _: any GitHubTransport) {
        self.init(applicationSupportDirectory: applicationSupportDirectory, git: git)
    }

    private init(applicationSupportDirectory: URL, git: @escaping @Sendable ([String], URL) async throws -> String) {
        self.applicationSupportDirectory = applicationSupportDirectory
        self.git = git
    }

    static var live: Self {
        Self(applicationSupportDirectory: .applicationSupportDirectory) { arguments, directory in
            let result = try await ProcessRunner.run("/usr/bin/git", arguments, in: directory, timeout: .seconds(300),
                                                     environmentPolicy: .harness)
            guard result.status == 0 else { throw AgentFailure(result.output.trimmingCharacters(in: .newlines)) }
            return result.output
        }
    }
}

public struct BenchmarkRunner: Sendable {
    private let makeTeam: @Sendable (EffectivePolicy, URL) -> AgentTeam?
    private let harness: HarnessSettings
    private let harnessBuild: HarnessBuild
    private let login: String
    private let environment: BenchmarkEnvironment

    public init(team: AgentTeam, harness: HarnessSettings, harnessBuild: HarnessBuild, login: String,
                environment: BenchmarkEnvironment) {
        self.init(harness: harness, harnessBuild: harnessBuild, login: login, environment: environment) { _, _ in team }
    }

    private init(harness: HarnessSettings, harnessBuild: HarnessBuild, login: String,
                 environment: BenchmarkEnvironment, makeTeam: @escaping @Sendable (EffectivePolicy, URL) -> AgentTeam?) {
        self.harness = harness
        self.harnessBuild = harnessBuild
        self.login = login
        self.environment = environment
        self.makeTeam = makeTeam
    }

    public func run(arguments: [String]) async throws -> BenchmarkReport {
        let directory = URL.currentDirectory()
        let plan = try BenchmarkCommand.plan(arguments: ["bench"] + arguments, workingDirectory: directory,
                                             harnessBuild: harnessBuild)
        return try await replay(plan, workingDirectory: directory)
    }

    public static func runCopilot(arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild,
                                  login: String) async -> BenchmarkCommandResult {
        await run(arguments: arguments, workingDirectory: workingDirectory, harnessBuild: harnessBuild, login: login)
    }

    public static func run(arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild,
                           login: String) async -> BenchmarkCommandResult {
        await run(arguments: arguments, workingDirectory: workingDirectory, harnessBuild: harnessBuild, login: login,
                  environment: .live, locate: { runtime in
                      switch runtime {
                      case .copilot: CopilotCLI.locate()
                      case .claudeCode: ClaudeCodeRuntime.locate()
                      }
                  }, makeTeam: { executable, policy, storage in
                      RepositorySession.agentTeam(policy: policy, guardStorage: storage) { _ in executable }
                  })
    }

    public static func run(arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild,
                           login: String, environment: BenchmarkEnvironment,
                           locateRuntime: @escaping @Sendable (String) -> String?,
                           makeTeam: @escaping @Sendable (String, EffectivePolicy) -> AgentTeam?) async -> BenchmarkCommandResult {
        await run(arguments: arguments, workingDirectory: workingDirectory, harnessBuild: harnessBuild, login: login,
                  environment: environment, locate: { locateRuntime($0.rawValue) },
                  makeTeam: { executable, policy, _ in makeTeam(executable, policy) })
    }

    private static func run(arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild, login: String,
                            environment: BenchmarkEnvironment, locate: @escaping @Sendable (BenchmarkRuntime) -> String?,
                            makeTeam: @escaping @Sendable (String, EffectivePolicy, URL) -> AgentTeam?) async -> BenchmarkCommandResult {
        await BenchmarkCommand.run(arguments: arguments, workingDirectory: workingDirectory, harnessBuild: harnessBuild) { plan in
            guard let executable = locate(plan.runtime) else {
                switch plan.runtime {
                case .copilot:
                    throw BenchmarkInputError("Copilot CLI not found; install it before running a benchmark.")
                case .claudeCode:
                    throw BenchmarkInputError("Claude Code not found; install Claude Code before running a benchmark.")
                }
            }
            let runner = BenchmarkRunner(harness: HarnessSettings(), harnessBuild: harnessBuild,
                                         login: login, environment: environment) { policy, storage in
                makeTeam(executable, policy, storage)
            }
            _ = try await runner.replay(plan, workingDirectory: workingDirectory, runtimeExecutable: executable)
            print("Benchmark reports written to \(plan.outputDirectory.path).")
        }
    }

    private func replay(_ plan: BenchmarkPlan, workingDirectory: URL, runtimeExecutable: String? = nil) async throws -> BenchmarkReport {
        let output = plan.outputDirectory
        let sources = plan.set.entries.map { source($0.repository, in: workingDirectory) }
        guard !Self.contains(output, in: environment.applicationSupportDirectory) else {
            throw BenchmarkInputError("Choose an --out folder outside Application Support.")
        }
        for source in sources {
            if let local = source.local, Self.contains(output, in: local) {
                throw BenchmarkInputError("Choose an --out folder outside the source repository '\(local.path)'.")
            }
        }
        let order = try plan.set.executionOrder()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var runs: [BenchmarkReport.EntryRun] = []
        for index in order {
            let entry = plan.set.entries[index]
            guard let category = BenchmarkReport.Category(rawValue: entry.category) else {
                throw BenchmarkInputError("Unknown benchmark category '\(entry.category)'.")
            }
            let identity = BenchmarkReport.SetEntry(position: index + 1, id: entry.id, repository: entry.repository,
                                                    commit: entry.commit, ticket: entry.ticket)
            let row = BenchmarkReport.Entry(id: entry.id ?? "entry-\(index + 1)", title: entry.ticket.title,
                                            category: category, budget: entry.budget, budgetUnit: entry.budgetUnit,
                                            setEntry: identity)
            for repetition in 1...plan.runs {
                try Task.checkCancellation()
                let folder = output.appending(path: "entry-\(index + 1)-run-\(repetition)", directoryHint: .isDirectory)
                runs.append(try await replayEntry(
                    entry, row: row, repetition: repetition, source: sources[index].argument, folder: folder, plan: plan,
                    runtimeExecutable: runtimeExecutable))
            }
        }
        let report = BenchmarkReport.build(from: runs, allowModified: plan.allowModified,
                                           harnessBuild: plan.harnessBuild, setIdentity: .init(set: plan.set))
        try report.write(to: output)
        return report
    }

    private func replayEntry(_ entry: BenchmarkEntry, row: BenchmarkReport.Entry, repetition: Int,
                             source: String, folder: URL, plan: BenchmarkPlan,
                             runtimeExecutable: String?) async throws -> BenchmarkReport.EntryRun {
        let started = ContinuousClock.now
        var repository: URL?
        var ledger: Ledger?
        var storage: URL?
        func result(_ baseline: BenchmarkReport.BaselineResult, reason: String? = nil) async -> BenchmarkReport.EntryRun {
            let elapsed = (ContinuousClock.now - started).components
            return .init(entry: row, runNumber: repetition, baseline: baseline,
                         ledger: await ledger?.allRecords() ?? [],
                         wallTime: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                         repository: repository, storage: storage, reason: reason, runtime: plan.runtime.rawValue)
        }

        let benchmarkAgent = (runtime: plan.runtime, executable: runtimeExecutable)
        let location: RepositoryLocation
        let config: RepoConfig
        let policy: EffectivePolicy
        let ticketStore: FileTicketStore
        let runLedger: Ledger
        let runStorage = folder.appending(path: "storage", directoryHint: .isDirectory)
        let budget = RunBudget(amount: entry.budget, unit: entry.budgetUnit)
        let context = BenchmarkSessionContext(startedBy: login, budget: budget,
                                              pipelineVariant: plan.variant, harnessBuild: plan.harnessBuild)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let clone = folder.appending(path: "repository", directoryHint: .isDirectory)
            do {
                _ = try await environment.git(
                    ["clone", "--no-local", "--no-checkout", "--no-recurse-submodules", "--", source, clone.path], folder)
            }
            catch { throw BenchmarkInputError("Could not clone '\(source)': \(error)") }
            repository = clone
            location = try await pin(entry.commit, in: clone)

            ticketStore = FileTicketStore(fileURL: runStorage.appending(path: "tracker.json"))
            runLedger = try Ledger(store: FileLedgerStore(fileURL: runStorage.appending(path: "ledger.jsonl")))
            try await runLedger.append([LedgerEvent(node: nil, by: .human(login), kind: .benchmarkSessionStarted(context))])
            ledger = runLedger
            storage = runStorage
            try ticketStore.save([])
            let scanned = await ReadinessScanner().scan(location, harness: harness, benchmark: true,
                                                        benchmarkAgent: benchmarkAgent)
            try await runLedger.record(scanned.scan)
            let blockers = scanned.scan.findings.filter { $0.severity == .blocker && $0.check != "baseline" }
            guard blockers.isEmpty, let ready = scanned.config else {
                let reasons = blockers.map(\.title).joined(separator: "; ")
                return await result(.setupFailed(reason: "Readiness blocked: \(reasons.isEmpty ? "no valid repository config" : reasons)"))
            }
            config = ready
            policy = scanned.policy
        } catch {
            try Task.checkCancellation()
            return await result(.setupFailed(reason: error.localizedDescription))
        }

        let baseline = try await BaselineRunner(storage: runStorage)
            .run(config: config, commit: location.commit, repo: location.root, ledger: runLedger, policy: policy)
        try Task.checkCancellation()
        try await runLedger.record(baseline)
        guard baseline.passed else { return await result(.failed) }
        let scanned = await ReadinessScanner().scan(location, harness: harness, baseline: baseline, benchmark: true,
                                                    benchmarkAgent: benchmarkAgent)
        try await runLedger.record(scanned.scan)

        let tracker = LocalTracker(project: "WORK", store: ticketStore)
        let session: RepositorySession
        do {
            let benchmarkPolicy = try RepositorySession.policy(policy, for: context)
            guard let team = makeTeam(benchmarkPolicy, runStorage) else {
                throw BenchmarkInputError("Could not create the \(plan.runtime.rawValue) agent team.")
            }
            session = try RepositorySession(
                location: location, storage: runStorage, ledger: runLedger, config: config, policy: benchmarkPolicy,
                team: team, tracker: tracker, benchmark: context)
        } catch {
            return await result(.setupFailed(reason: "Could not set up benchmark session: \(error)"))
        }
        let ticket = await tracker.createTicket(title: entry.ticket.title, description: entry.ticket.description,
                                                acceptanceCriteria: entry.ticket.acceptanceCriteria, by: .human(login))
        let reason = try await drive(session, tracker: tracker, ticket: ticket.key)
        return await result(.passed, reason: reason)
    }

    private func drive(_ session: RepositorySession, tracker: LocalTracker, ticket: String) async throws -> String? {
        let author = Participant.benchmark(onBehalfOf: login)
        var gate: (ticket: String, command: HarnessCommand)? = (ticket, .breakdown)
        while true {
            try Task.checkCancellation()
            let signal = gate
            gate = nil
            let before = await session.ledger.workingState().asOf
            if let signal { await tracker.addLabel(signal.command.label, to: signal.ticket, by: author) }
            let round = await session.step(waitForAgents: true)
            if let stop = round.safeStop {
                await session.reconciler.waitForAgents()
                return stop
            }
            if let signal,
               let rejection = await session.ledger.records(after: before, limit: .max).compactMap({ record -> String? in
                   guard case .signalRejected(let ticket, let command, let reason) = record.event.kind,
                         ticket == signal.ticket, command == signal.command else { return nil }
                   return reason
               }).first {
                return rejection
            }
            guard round.isIdle else { continue }
            if await session.reconciler.benchmarkBudgetReached() { return nil }
            if let next = await session.reconciler.nextBenchmarkGate() {
                gate = next
            } else if let due = round.retryDue {
                try await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow)))
            } else {
                return nil
            }
        }
    }

    private func pin(_ revision: String, in clone: URL) async throws -> RepositoryLocation {
        do {
            let commit = try await environment.git(["rev-parse", "--verify", "--end-of-options", "\(revision)^{commit}"], clone)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await environment.git(["-c", "submodule.recurse=false", "checkout", "-B", "main", commit], clone)
            _ = try await environment.git(["remote", "remove", "origin"], clone)
            return RepositoryLocation(root: clone, identity: clone.deletingLastPathComponent().lastPathComponent,
                                      branch: "main", commit: commit)
        } catch {
            throw BenchmarkInputError("Could not set up pinned commit '\(revision)': \(error)")
        }
    }

    private func source(_ value: String, in directory: URL) -> (argument: String, local: URL?) {
        let local: URL
        // A colon before the first slash is Git's URL or scp syntax, not a local path.
        if let url = URL(string: value), url.isFileURL {
            local = url
        } else if value.prefix(while: { $0 != "/" }).contains(":") {
            return (value, nil)
        } else {
            local = URL(filePath: value, directoryHint: .isDirectory, relativeTo: directory).absoluteURL
        }
        let resolved = local.standardizedFileURL.resolvingSymlinksInPath()
        let sourceRoot = resolved.lastPathComponent == ".git" ? resolved.deletingLastPathComponent() : resolved
        return (local.path, sourceRoot)
    }

    private static func contains(_ child: URL, in parent: URL) -> Bool {
        let child = child.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parent = parent.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return child.starts(with: parent)
    }
}
