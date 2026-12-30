import AgentOSAdapters
import AgentOSCore
import AgentOSUI
import AppKit
import Observation

/// The harness on one real repo: the read-only readiness scan, the repo's config and effective policy, the
/// baseline, the repo's tracker (local, or GitHub Issues when its config says so) and, once nothing blocks it, Copilot agents working through a `RepositorySession`.
/// Everything is recorded in the repo's own ledger, outside the repo (see `RepositoryStorage`).
@Observable @MainActor
final class RepositoryModel: HarnessActions {
    let url: URL
    let view = HarnessViewModel()
    private(set) var root: URL?
    private(set) var storage: URL?
    /// The harness's limits (Settings window); a change means a rescan.
    var harness = HarnessSettings()
    /// Why agents can't start: the scan's blockers, or a missing Copilot CLI. Empty when a session is ready.
    private(set) var startBlockers: [String] = ["Scanning…"]
    var isRunning = false
    var isBusy = false
    /// Shown only for rounds that take noticeable time.
    var showsActivity = false
    var canWork: Bool { session != nil }
    /// Only a missing or old baseline keeps agents from starting, so Run can run the baseline first.
    private(set) var canRunAfterBaseline = false
    @ObservationIgnored private var storagePaths = StoragePaths()
    @ObservationIgnored private var location: RepositoryLocation?
    /// Settings changed while a scan was running.
    @ObservationIgnored private var rescanAgain = false
    /// Start Run once the scans under way (and any they queued) have finished, if nothing blocks agents then.
    @ObservationIgnored private var startAfterRescan = false
    @ObservationIgnored private var ledger: Ledger?
    /// Keeps other windows and app copies from writing this repo's ledger while this window has it open.
    @ObservationIgnored private var storageLock: StorageLock?
    @ObservationIgnored private var ledgerSession: HarnessLedgerSession?
    @ObservationIgnored private var tracker: (any TicketBoard)?
    /// What `tracker` was made for: the scan's choice and the GitHub account from Settings.
    @ObservationIgnored private var trackerMadeFor: (choice: TrackerChoice, account: String?)?
    @ObservationIgnored private var session: RepositorySession?
    /// One harness runs the repo at a time while its tickets are on GitHub, where other Macs read them too.
    @ObservationIgnored private var lease: RepositoryLease?
    /// The GitHub account `lease` reaches the remote as.
    @ObservationIgnored private var leaseAccount: String?
    @ObservationIgnored private var recovered = false
    /// A scan is under way (until its session has started and tickets are read); `view.isScanning` only covers the
    /// readiness scan itself, so the findings don't wait for GitHub.
    @ObservationIgnored private var scanInProgress = false
    @ObservationIgnored private var workflowComparisonProblem: String?
    @ObservationIgnored private var isClosed = false
    /// An export or import has the repo's storage: no scan opens the ledger until it is finished.
    private(set) var isMoving = false
    /// Owns Run and the session's agents across rounds: pausing, draining before a new session, closing.
    @ObservationIgnored private let lifecycle = HarnessLifecycleController(session: nil)
    @ObservationIgnored private let scanner = ReadinessScanner()
    @ObservationIgnored private let follower = LedgerFollower()

    let terminal: RepositoryTerminalSession

    init(url: URL) {
        self.url = url
        terminal = RepositoryTerminalSession(repository: url, environment: ProcessInfo.processInfo.environment)
        view.actions = self
        view.offersLedgerCutBack = true
        view.you = NSUserName()
        HarnessLifecycle.repositories.add(self)
        lifecycle.runStep = { [weak self] in await self?.step() }
    }

    var name: String { (root ?? url).lastPathComponent }
    private var human: Participant { .human(view.you.isEmpty ? NSUserName() : view.you) }

    func rescan() async {
        guard !isClosed, !isMoving else { return }
        guard !scanInProgress else {
            rescanAgain = true
            return
        }
        scanInProgress = true
        await scanOnce()
        while rescanAgain {
            rescanAgain = false
            await scanOnce()
        }
        scanInProgress = false
        view.isScanning = false
        if startAfterRescan {
            startAfterRescan = false
            if canWork { setRunning(true) }
            else { log("Not starting the agents: " + startBlockers.joined(separator: "; ")) }
        }
        // Outside the scan guard: tickets and history that are slow to read don't hold up the next scan or Run.
        await refresh()
    }

    private func scanOnce() async {
        view.isScanning = true
        defer { view.isScanning = false }
        let location: RepositoryLocation
        switch await scanner.locate(url) {
        case .blocked(let result):
            root = result.root
            view.isScanning = false
            show(result)
            startBlockers = RepositorySession.blockers(result.scan)
            canRunAfterBaseline = false
            log("Scanned \(url.path): \(result.scan.summary). Not recorded: no repo to record it for.")
            return
        case .repo(let found):
            location = found
        }
        self.location = location
        root = location.root
        do {
            let ledger = try await openLedger(location.identity)
            let unfinishedMove = storage.flatMap { HarnessMove.importBlocker(storage: $0) }
            let sealedMove = HarnessMove.blocker(await ledger.workingState())
            if let moved = unfinishedMove ?? sealedMove {
                // Sealed, or a move still coming in: nothing is recorded or recovered, no scan or session.
                view.isScanning = false
                startBlockers = [moved]
                canRunAfterBaseline = false
                view.unrecordedSafeStop = moved
                log("⛔️ \(moved)")
                return
            }
            let chainProblem = await ledger.chainProblem()?.problem
            if !recovered, chainProblem == nil {
                let notes = try await RepositorySession.recoverInterruptedRuns(in: ledger)
                recovered = true
                view.activity.insert(contentsOf: notes, at: 0)
            }
            let baseline = await ledger.workingState().baseline
            let result = await scanner.scan(location, harness: harness, baseline: baseline)
            let workflow = await scannedWorkflow(result.policy, at: location)
            view.isScanning = false
            show(result)
            view.currentWorkflowSettings = workflow
            useTracker(result.tracker)
            guard !isClosed else { return }
            if chainProblem == nil {
                let recorded = try await ledger.record(result.scan)
                log("Scanned: \(result.scan.summary). " + (recorded ? "Recorded in the ledger." : "Same as the last recorded scan."))
            } else {
                log("Scanned: \(result.scan.summary). Not recorded: the ledger's chain is broken.")
            }
            await startSession(result, baseline: baseline, at: location, ledger: ledger)
        } catch let busy as StorageLock.Busy {
            startBlockers = [busy.description]
            canRunAfterBaseline = false
            log("⛔️ \(busy)")
        } catch {
            if ledger == nil {
                startBlockers = ["Couldn't open the ledger: \(error)"]
                canRunAfterBaseline = false
            }
            log("⛔️ Couldn't record the scan: \(error)")
        }
    }

    /// A new session for every scan, so agents always work with the current config and policy. The old session's
    /// round and agents (including those started by earlier rounds) finish first; Run continues with the new one.
    private func startSession(_ result: ScannedRepository, baseline: Baseline?, at location: RepositoryLocation,
                              ledger: Ledger) async {
        guard !isClosed else { return }
        let wasRunning = isRunning
        let chainBlocker = await ledger.chainProblem()?.problem.map {
            "The ledger's chain is broken at #\($0.position): cut it back in the Ledger pane"
        }
        if let running = await session?.reconciler.busyNodes, !running.isEmpty {
            log("Waiting for the agents on \(running.sorted().joined(separator: ", ")) to finish before using the new scan…")
        }
        do {
            try await lifecycle.replaceSession { [self] in
                session = nil
                canRunAfterBaseline = false
                guard !isClosed, let storage else {
                    await lease?.release()
                    return nil
                }
                var blockers = RepositorySession.blockers(result.scan)
                let team = RepositorySession.agentTeam(policy: result.policy, guardStorage: storage)
                if team == nil {
                    let cli = result.policy.agentRuntime == "claude-code" ? "Claude Code (claude)" : "Copilot CLI"
                    blockers.append("\(cli) not found")
                }
                if let chainBlocker { blockers.append(chainBlocker) }
                guard blockers.isEmpty, let config = result.config, let team else {
                    // No session to run the repo, so another Mac's harness may.
                    await lease?.release()
                    startBlockers = blockers
                    canRunAfterBaseline = team != nil && result.config != nil && chainBlocker == nil
                        && RepositorySession.onlyBaselineBlocks(result.scan, baseline: baseline)
                    return nil
                }
                let shared = tracker is GitHubIssuesTracker
                if !shared { await lease?.release() }
                if shared, lease != nil, leaseAccount != harness.githubAccount {
                    // Signed in as the account the tracker now uses, like the rest of the harness.
                    await lease?.release()
                    lease = nil
                }
                if shared, lease == nil {
                    lease = await RepositoryLease.forRepository(
                        at: location.root, storage: storage, githubAccount: harness.githubAccount)
                    leaseAccount = harness.githubAccount
                }
                session = try RepositorySession(
                    location: location, storage: storage, ledger: ledger, config: config, policy: result.policy,
                    team: team, tracker: tracker,
                    lease: shared ? lease : nil)
                startBlockers = []
                return session
            }
        } catch {
            startBlockers = ["Couldn't prepare the workspace: \(error)"]
            canRunAfterBaseline = false
        }
        isRunning = false
        if wasRunning { setRunning(true) }
    }

    // MARK: Agents

    /// One reconciler round. It returns without waiting for the agents it starts.
    func step() async {
        guard !isBusy, session != nil else { return }
        isBusy = true
        let indicator = Task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { showsActivity = true }
        }
        let report = await lifecycle.step()
        indicator.cancel()
        showsActivity = false
        isBusy = false
        view.unrecordedSafeStop = report.safeStop
        let heldElsewhere = await session?.runHeldElsewhere()
        view.offersRunTakeOver = report.safeStop != nil && heldElsewhere != nil
        if let stop = report.safeStop {
            log("⛔️ \(stop)")
            setRunning(false)
        }
        for action in report.actions { log(action) }
        await refreshCurrentWorkflow()
        await refresh()
    }

    /// Run = a round about every 2 seconds while the window is open. Pause leaves running agents working.
    func setRunning(_ running: Bool) {
        lifecycle.setRunning(running)
        isRunning = lifecycle.isRunning
    }

    /// The window closed: stop Run and stop following the ledger.
    func close() async {
        await shutdown(reason: "repository window closed")
        follower.stop()
        // Writes already handed to the ledger finish before another window may open it.
        _ = await ledger?.chainProblem()
        storageLock?.release()
        storageLock = nil
    }

    /// Stops the agents (recording `reason` on their runs) and waits for their cleanup.
    func shutdown(reason: String) async {
        isClosed = true
        await terminal.closeAndWait()
        await lifecycle.shutdown(reason: reason)
        isRunning = false
        await refresh()
    }

    func stopRun(node: NodeID, run: RunID, by person: String) async {
        guard let session, await session.ledger.workingState().nodes[node]?.activeRun?.run == run else { return }
        do { try await session.reconciler.stopRun(run, by: person) }
        catch { log("Couldn't stop \(run): \(error)") }
        await refresh()
    }

    func stopPreview(run: RunID, by person: String) async {
        guard let session, await session.ledger.workingState().runningPreviews.values.contains(where: { $0.run == run })
        else { return }
        do { try await session.reconciler.stopRun(run, by: person) }
        catch { log("Couldn't stop \(run): \(error)") }
        await refresh()
    }

    /// A person takes the repo over from the harness on another Mac (Needs attention, after confirming), then Run.
    func takeOverRun() async {
        guard let session else { return }
        do {
            try await session.takeOverLease()
        } catch {
            log("⛔️ \(error)")
            return
        }
        log("🧑‍🔧 \(view.you) took this repo over from the harness on the other Mac.")
        view.unrecordedSafeStop = nil
        view.offersRunTakeOver = false
        setRunning(true)
    }

    /// Stops Run and waits for a round already under way and for every agent the session started.
    func stopAndWait() async {
        await lifecycle.stopAndWait()
        isRunning = false
    }

    // MARK: Baseline and ledger

    func runBaseline() async {
        guard await recordBaseline() else { return }
        await rescan()
    }

    /// Run when only a missing or old baseline blocks agents: the baseline, a rescan, then Run if nothing blocks.
    func runBaselineThenStart() async {
        guard canRunAfterBaseline, await recordBaseline() else { return }
        startAfterRescan = true
        await rescan()
    }

    /// Runs the baseline on the scanned commit and records it; false if it couldn't start.
    private func recordBaseline() async -> Bool {
        guard !view.isRunningBaseline, let location, let config = view.config, let storage, let ledger else { return false }
        view.isRunningBaseline = true
        log("Running the baseline on \(location.branch) at \(location.commit.prefix(8))…")
        let baseline = await BaselineRunner(storage: storage).run(config: config, commit: location.commit, repo: location.root)
        guard !isClosed else { return false }
        do {
            try await ledger.record(baseline)
            log("Baseline \(baseline.passed ? "passed" : "FAILED") in \(baseline.seconds)s: \(baseline.summary)")
        } catch {
            log("⛔️ Couldn't record the baseline: \(error)")
        }
        view.isRunningBaseline = false
        return true
    }

    func verifyChain() async { view.chain = await ledger?.verifyChain() }

    /// A person's repair of a broken ledger (Ledger pane, after confirming): Run stops, the records from the break
    /// on move, unchanged, to a file beside the ledger, the ledger reopens on its intact part with the cut recorded,
    /// and the repo is scanned again.
    func cutBackLedger() async {
        guard let location, storageLock != nil, !isClosed else { return }
        await stopAndWait()
        let store = RepositoryStorage.ledgerStore(for: location.identity)
        let cut: LedgerCutBack?
        do {
            // Without a ledger (its file couldn't be read) nothing in this window appends; the storage lock keeps
            // other windows out.
            if let ledger { cut = try await ledger.exclusively { try store.cutBackToIntactPart() } }
            else { cut = try store.cutBackToIntactPart() }
        } catch {
            log("⛔️ Couldn't cut the ledger back: \(error)")
            return
        }
        guard let cut else {
            log("The ledger file is intact: nothing to cut back.")
            return await verifyChain()
        }
        do {
            let reopened = try Ledger(store: store)
            try await reopened.append([LedgerEvent(node: nil, by: human, kind: .ledgerCutBack(
                keptRecords: cut.keptRecords, movedRecords: cut.movedRecords, movedTo: cut.movedTo.lastPathComponent))])
            // The tracker remembers observations from the old ledger and would write them back into the new one.
            tracker = nil
            trackerMadeFor = nil
            recovered = false
            adopt(reopened, identity: location.identity)
            await ledgerSession?.restore(from: reopened)
            view.chain = await reopened.verifyChain()
            log("🧑‍🔧 Ledger cut back to its \(cut.keptRecords) intact records; \(cut.movedRecords) moved to "
                + "\(cut.movedTo.lastPathComponent).")
        } catch {
            log("⛔️ Couldn't reopen the ledger after cutting it back: \(error)")
            return
        }
        await rescan()
    }

    /// Recorded paths name the storage folder of the Mac they were recorded on; after a move, the files are here.
    func open(_ path: String) { NSWorkspace.shared.open(URL(filePath: storagePaths.resolve(path))) }

    // MARK: Moving to another Mac

    /// Why this window can't hand the repo's storage to an export or import right now.
    func moveRefusal() async -> String? {
        if isMoving { return "A move is already under way in this window." }
        if isClosed { return "The window is closing." }
        if location == nil || scanInProgress { return "The repo is being scanned: try again in a moment." }
        if view.isRunningBaseline { return "The baseline is running: wait for it to finish." }
        if let busy = await session?.reconciler.busyNodes, !busy.isEmpty {
            return "Agents are working on \(busy.sorted().joined(separator: ", ")): stop Run and let them finish first."
        }
        return nil
    }

    /// Seals this Mac's ledger for the repo and writes a move folder into `parent` (File → Export Harness…).
    func exportHarness(to parent: URL) async throws -> HarnessMove.Exported {
        let person = person
        let account = harness.githubAccount
        return try await withStorageReleased {
            try await HarnessMove.export($0, to: parent, by: person, githubAccount: account)
        }
    }

    /// Brings the move in `folder` into this window's clone (File → Import Harness…).
    func importHarness(from folder: URL) async throws -> HarnessMove.Imported {
        let person = person
        let account = harness.githubAccount
        return try await withStorageReleased {
            try await HarnessMove.importFolder(folder, into: $0, by: person, githubAccount: account)
        }
    }

    private var person: String { view.you.isEmpty ? NSUserName() : view.you }

    /// Drains the session and lets go of the ledger and the storage lock while `work` (an export or import, which
    /// takes the lock itself) runs, then opens the repo's ledger again (the moved one, after an import) and rescans.
    private func withStorageReleased<T>(_ work: (RepositoryLocation) async throws -> T) async throws -> T {
        if let refusal = await moveRefusal() { throw HarnessMove.Refused(refusal) }
        guard let location else { throw HarnessMove.Refused("The repo hasn't been scanned yet.") }
        isMoving = true
        startBlockers = ["Moving the harness…"]
        canRunAfterBaseline = false
        log("🧑‍🔧 \(person) is moving the harness for \(location.root.lastPathComponent): agents stopped.")
        await stopAndWait()
        try? await lifecycle.replaceSession { [self] in
            await lease?.release()
            lease = nil
            session = nil
            return nil
        }
        // Writes already handed to the ledger finish before the move reads it.
        _ = await ledger?.chainProblem()
        ledger = nil
        tracker = nil
        trackerMadeFor = nil
        recovered = false
        storageLock?.release()
        storageLock = nil
        let result: Result<T, any Error>
        do { result = .success(try await work(location)) } catch { result = .failure(error) }
        isMoving = false
        view.unrecordedSafeStop = nil
        if !isClosed, let reopened = try? await openLedger(location.identity) {
            await ledgerSession?.restore(from: reopened)
        }
        await rescan()
        return try result.get()
    }

    func openRepoConfig() {
        guard let root else { return }
        view.openRepoConfig(prepare: { draft in
            let (file, created) = try RepoConfigFile.prepare(in: root, draft: draft)
            if created {
                log("Wrote \(draft == nil ? "an empty" : "the draft") \(RepoConfig.path) in your checkout. "
                    + "Commit it on \(location?.branch ?? "the default branch"), then rescan.")
            }
            return file
        }, open: { file in
            NSWorkspace.shared.open(file)
        })
        if let error = view.repoConfigFileError {
            log("⛔️ \(error)")
        }
    }

    // MARK: Watching agents work

    func worktree(of node: NodeID) -> URL? { session.flatMap { WorkingCopy.existing($0.workspace.worktree(for: node)) } }

    func agentLog(of node: NodeID, run: RunID) -> URL? {
        session.flatMap { WorkingCopy.agentLog(in: $0.workspace.artifactsDirectory, node: node, run: run) }
    }

    func changes(of node: NodeID) async -> String {
        guard let session else { return "No session: agents can't run on this repo right now." }
        do { return try await session.workspace.changes(for: node) } catch { return "Couldn't read the changes: \(error)" }
    }

    func reveal(_ url: URL) { WorkingCopy.reveal(url) }
    func openInXcode(_ url: URL) { WorkingCopy.openInXcode(url) }

    func revealRepository() { NSWorkspace.shared.activateFileViewerSelecting([root ?? url]) }

    func revealStorage() {
        guard let storage else { return }
        NSWorkspace.shared.activateFileViewerSelecting([storage])
    }

    private func openLedger(_ identity: String) async throws -> Ledger {
        if let ledger { return ledger }
        if storageLock == nil { storageLock = try RepositoryStorage.lock(for: identity) }
        storage = RepositoryStorage.directory(for: identity)
        let ledger: Ledger
        do {
            ledger = try Ledger(store: RepositoryStorage.ledgerStore(for: identity))
        } catch {
            // An unreadable line: the Ledger pane offers cutting the file back to the records before it.
            view.chain = ChainReport(checked: 0, problem: .init(position: 0, reason: "\(error)"))
            view.unrecordedSafeStop = "The ledger can't be read (\(error)). Cut it back in the Ledger pane."
            throw error
        }
        adopt(ledger, identity: identity)
        storagePaths = await ledger.workingState().storagePaths
        if let report = await ledger.chainProblem(), let problem = report.problem {
            view.chain = report
            view.unrecordedSafeStop = Reconciler.integritySafeStop(problem)
            log("⛔️ \(Reconciler.integritySafeStop(problem))")
        }
        return ledger
    }

    /// Makes `ledger` this window's ledger: history, the local tracker until a scan picks one, following its appends.
    private func adopt(_ ledger: Ledger, identity: String) {
        self.ledger = ledger
        if ledgerSession == nil { ledgerSession = HarnessLedgerSession(view: view, source: ledger) }
        useTracker(.local)
        follower.follow(ledger) { [weak self] in await self?.refresh() }
    }

    /// The same tracker across scans (a session per scan), replaced only when the config or account changes.
    private func useTracker(_ choice: TrackerChoice) {
        guard let storage else { return }
        let account = harness.githubAccount
        if let made = trackerMadeFor, made.choice == choice, made.account == account { return }
        tracker = RepositorySession.tracker(choice, storage: storage, githubAccount: account)
        trackerMadeFor = (choice, account)
        if let tracker { log("Tickets: \(tracker.name)") }
    }

    private func show(_ result: ScannedRepository) {
        view.readiness = result.scan
        view.policy = result.policy
        view.currentWorkflowSettings = nil
        view.config = result.config
        view.signals = HarnessCommand.allCases.filter(result.policy.policy.allowedSignals.contains)
        view.configDraft = result.draft
    }

    private func scannedWorkflow(_ effective: EffectivePolicy, at location: RepositoryLocation) async -> RequirementWorkflowSettings? {
        guard let team = RepositorySession.agentTeam(executable: CopilotCLI.locate() ?? "copilot", policy: effective)
        else { return nil }
        do {
            let instructions: PinnedReviewInstructions?
            if let path = effective.policy.review.instructions {
                guard let file = try await RepositoryWorkspace.committedWorkflowFile(
                    at: path, commit: location.commit, in: location.root)
                else { throw AgentFailure("Review instructions \(path) are missing on the default branch.") }
                instructions = PinnedReviewInstructions(path: path, committed: file)
            } else {
                instructions = nil
            }
            noteWorkflowComparisonProblem(nil)
            return RequirementWorkflowSettings(policy: effective.policy, team: team, reviewInstructions: instructions)
        } catch {
            noteWorkflowComparisonProblem(error)
            return nil
        }
    }

    private func refreshCurrentWorkflow() async {
        guard !scanInProgress, let reconciler = session?.reconciler else { return }
        do {
            let settings = try await reconciler.currentWorkflowSettings()
            guard !scanInProgress, reconciler === session?.reconciler else { return }
            view.currentWorkflowSettings = settings
            noteWorkflowComparisonProblem(nil)
        } catch {
            guard !scanInProgress, reconciler === session?.reconciler else { return }
            view.currentWorkflowSettings = nil
            noteWorkflowComparisonProblem(error)
        }
    }

    private func noteWorkflowComparisonProblem(_ error: (any Error)?) {
        let reason = error.map { String(describing: $0) }
        if let reason, reason != workflowComparisonProblem {
            log("⚠️ Couldn't compare pinned workflow settings: \(reason)")
        }
        workflowComparisonProblem = reason
    }

    private func refresh() async {
        if let tracker {
            view.tickets = await tracker.tickets()
            for problem in await tracker.takeProblems() { log("⚠️ Tracker: \(problem)") }
        }
        await ledgerSession?.refresh()
        if let ledger { storagePaths = await ledger.workingState().storagePaths }
    }

    private func log(_ message: String) {
        view.activity.insert("\(Date.now.formatted(date: .omitted, time: .standard))  \(message)", at: 0)
        view.activity = Array(view.activity.prefix(300))
    }

    // MARK: The tracker (local: private to this Mac, outside the repo; or the repo's GitHub issues)

    func addLabel(_ name: String, to key: String) async { await tracker?.addLabel(name, to: key, by: human); await refresh() }
    func removeLabel(_ name: String, from key: String) async { await tracker?.removeLabel(name, from: key); await refresh() }
    func comment(_ text: String, on key: String) async { await tracker?.addComment(text, to: key, by: human); await refresh() }

    func createTicket(title: String, description: String, criteria: [String], blockedBy: [String]) async {
        _ = await tracker?.newTicket(title: title, description: description, acceptanceCriteria: criteria,
                                     blockedBy: blockedBy, by: human)
        await refresh()
    }

    func edit(_ key: String, title: String, description: String, criteria: [String], blockedBy: [String]) async {
        await tracker?.edit(key, title: title, description: description, acceptanceCriteria: criteria, blockedBy: blockedBy)
        await refresh()
    }
}
