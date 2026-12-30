import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSUI
import AppKit
import Foundation
import Observation

/// Runs the simulation behind the window. The simulation's actors are the source of truth; this copies
/// snapshots into the shared `HarnessViewModel` for the panes, and answers their requests.
@Observable @MainActor
final class SimulatorModel: HarnessActions {
    enum AgentMode: String, CaseIterable, Identifiable {
        case scripted = "Scripted agents"
        case copilot = "Copilot CLI agents"
        var id: String { rawValue }
    }

    let directory: URL
    private(set) var simulation: Simulation
    let view = HarnessViewModel()
    var externalItems: [ExternalItem] = []
    var isRunning: Bool { view.isRunning }
    var isBusy = false
    /// Shown only for rounds that take noticeable time, so fast idle rounds don't make the toolbar flicker.
    var showsActivity = false
    var agentMode = AgentMode.scripted { didSet { Task { await applyAgentMode() } } }
    var you: String { view.you }
    /// Owns Run and the simulation's agents across rounds: pausing, draining before a reset or restore, quitting.
    @ObservationIgnored private let lifecycle: HarnessLifecycleController
    @ObservationIgnored private let follower = LedgerFollower()
    @ObservationIgnored private let ledgerSession: HarnessLedgerSession
    @ObservationIgnored private var requestHandler: HarnessRequestHandler?
    private var harness: HarnessSettings
    private static let baselineConfig = RepoConfig(test: .init(command: "swift test"))

    init(settings: HarnessSettings = HarnessSettings(),
         directory: URL = URL.applicationSupportDirectory.appending(path: "AgentOSSimulator")) {
        self.directory = directory
        harness = settings
        let simulation = Self.open(directory)
        self.simulation = simulation
        ledgerSession = HarnessLedgerSession(view: view, source: simulation.ledger)
        lifecycle = HarnessLifecycleController(reconciler: simulation.reconciler, interval: .seconds(1))
        view.actions = self
        lifecycle.runStep = { [weak self] in await self?.step() }
        HarnessLifecycle.simulators.add(self)
        view.offersLedgerDemo = true
        view.config = Self.baselineConfig
        view.extraLabels = ("Simulation (make agents misbehave)", ["sim:fail-once", "sim:always-fail", "sim:stuck", "sim:ask", "sim:assume"])
        followLedger()
        Task { await connectClient() }
    }

    private static func open(_ directory: URL) -> Simulation {
        do { return try Simulation(directory: directory) }
        catch { fatalError("Couldn't open simulation at \(directory.path): \(error)") }
    }

    var human: Participant { .human(you.isEmpty ? "Someone" : you) }

    // MARK: Harness

    /// One reconciler round, like the harness waking up once. It returns without waiting for the agents it starts.
    func step() async {
        guard !isBusy else { return }
        isBusy = true
        let indicator = Task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { showsActivity = true }
        }
        let report = await lifecycle.step()
        indicator.cancel()
        showsActivity = false
        isBusy = false
        if let stop = report.safeStop { await recordPause(stop) }
        log(report)
        await refresh()
    }

    /// Drains the simulation (Run, a round under way and every agent it started), then replaces it, so nothing
    /// from the old one writes to files being reset or restored.
    private func replaceSimulation(_ body: () async throws -> Void) async {
        do {
            try await lifecycle.replaceSession {
                await requestHandler?.close()
                try await body()
                return simulation.reconciler
            }
        }
        catch { view.activity.insert("⛔️ \(error)", at: 0) }
    }

    private func applyAgentMode() async {
        switch agentMode {
        case .scripted:
            await simulation.reconciler.setTeam(.scripted)
        case .copilot:
            guard let path = CopilotCLI.locate() else {
                view.activity.insert("Copilot CLI not found; staying on scripted agents.", at: 0)
                agentMode = .scripted
                return
            }
            var cli = CopilotCLI(executable: path)
            cli.agentGuard = CopilotGuardConfiguration.forHarness(
                mode: simulation.reconciler.policy.agentGuard, storage: directory)
            await simulation.reconciler.setTeam(.copilot(cli))
        }
        view.activity.insert("Agents: \(agentMode.rawValue)", at: 0)
        await refreshCurrentWorkflow()
    }

    private func log(_ report: RoundReport) {
        view.unrecordedSafeStop = report.safeStop
        if let stop = report.safeStop {
            view.activity.insert("⛔️ \(stop)", at: 0)
        }
        let time = Date.now.formatted(date: .omitted, time: .standard)
        view.activity.insert(contentsOf: report.actions.map { "\(time)  \($0)" }, at: 0)
        view.activity = Array(view.activity.prefix(300))
    }

    // MARK: Human actions in the tracker / other system

    func addExternal(key: String, title: String, owner: String) async { await simulation.external.add(key: key, title: title, owner: owner); await refresh() }
    func deliver(_ key: String) async { await simulation.external.deliver(key); await refresh() }

    // MARK: Ledger

    func verifyChain() async { view.chain = await simulation.ledger.verifyChain() }

    func tamperWithLedger() async {
        try? await simulation.tamperWithLedgerForDemo()
        await verifyChain()
        view.activity.insert("🕵️ Someone edited a ledger record directly on disk.", at: 0)
    }

    /// Stands in for a human restoring a verified backup, then restarting the harness on it.
    func restoreLedger() async {
        var restored = false
        await replaceSimulation {
            restored = (try? await simulation.restoreLedgerAfterTamperDemo()) == true
            if restored { simulation = Self.open(directory) }
        }
        guard restored else {
            await connectClient()
            return
        }
        view.activity.insert("🧑‍🔧 Ledger restored from the copy taken before the tamper.", at: 0)
        await reopened()
        await verifyChain()
    }

    // MARK: Lifecycle

    func shutdown(reason: String) async {
        await lifecycle.shutdown(reason: reason)
        await requestHandler?.close()
        await recordPause(reason)
    }

    func loadDemo() async { await simulation.loadDemo(by: you); await refresh() }
    func loadConflictingTicket() async { await simulation.loadConflictingTicket(by: you); await refresh() }

    func reset() async {
        await replaceSimulation {
            try? Simulation.reset(directory: directory)
            simulation = Self.open(directory)
        }
        followLedger()
        view.activity = ["Reset."]
        view.chain = nil
        await connectClient()
        await applyAgentMode()
        await refresh()
    }

    /// Like restarting the harness process: reload everything from disk and reclaim unfinished runs.
    func restartHarness() async {
        await replaceSimulation { simulation = Self.open(directory) }
        await reopened()
    }

    private func reopened() async {
        followLedger()
        await connectClient()
        await applyAgentMode()
        let notes = await simulation.reconciler.recoverAfterRestart()
        view.activity.insert(contentsOf: ["🔄 Harness restarted from the ledger."] + notes, at: 0)
        await refresh()
    }

    func openWorkspace() { NSWorkspace.shared.open(simulation.workspace.root) }
    func open(_ path: String) { NSWorkspace.shared.open(URL(filePath: path)) }

    private func followLedger() { follower.follow(simulation.ledger) { [weak self] in await self?.refresh() } }

    // MARK: Watching agents work

    func worktree(of node: NodeID) -> URL? { WorkingCopy.existing(simulation.workspace.worktree(for: node)) }

    func agentLog(of node: NodeID, run: RunID) -> URL? {
        WorkingCopy.agentLog(in: simulation.workspace.artifactsDirectory, node: node, run: run)
    }

    func changes(of node: NodeID) async -> String {
        do { return try await simulation.workspace.changes(for: node) } catch { return "Couldn't read the changes: \(error)" }
    }

    func reveal(_ url: URL) { WorkingCopy.reveal(url) }
    func openInXcode(_ url: URL) { WorkingCopy.openInXcode(url) }

    func refresh() async {
        await view.refreshConnection()
        await ledgerSession.refresh()
        view.signals = HarnessCommand.allCases.filter(simulation.reconciler.policy.allowedSignals.contains)
        if view.currentWorkflowSettings == nil { await refreshCurrentWorkflow() }
        externalItems = await simulation.external.items()
    }

    private func recordPause(_ reason: String) async {
        do { try await simulation.ledger.recordHarnessPause(reason: reason) }
        catch { view.activity.insert("⛔️ Couldn't record the pause: \(error)", at: 0) }
    }

    private func connectClient() async {
        let simulation = simulation
        await recordPause("the simulator reopened")
        let handler = HarnessRequestHandler(ledger: simulation.ledger, settings: harness,
            didRecordRunState: { [weak self] running in await self?.applyRunState(running, to: simulation) }
        ) { [weak self] command, actor in
            guard let self else { return .rejected("The simulator is closed.") }
            return await self.perform(command, by: actor, in: simulation)
        }
        requestHandler = handler
        let connection = InProcessHarnessClientConnection(
            ledger: simulation.ledger, tracker: simulation.tracker.adapter, storage: simulation.workspace.root, handler: handler)
        await ledgerSession.restore(from: connection)
        view.readiness = nil
        await view.connect(connection, tracker: simulation.tracker)
        await refresh()
    }

    private func applyRunState(_ running: Bool, to simulation: Simulation) {
        if self.simulation === simulation { lifecycle.setRunning(running) }
    }

    func applySettings(_ edit: HarnessSettingEdit) async -> Bool {
        guard await view.send(.changeSettings([edit])), let saved = view.settings else { return false }
        harness = saved
        return true
    }

    private func perform(_ command: HarnessRequest.Command, by actor: Participant, in simulation: Simulation) async -> HarnessReply.Outcome {
        guard self.simulation === simulation, !lifecycle.isReplacing, !lifecycle.isShutDown,
              case .human(let person) = actor else {
            return .rejected("The simulator isn't available. Wait for it to reopen and try again.")
        }
        let ledger = simulation.ledger
        do {
            switch command {
            case .setRunning:
                break
            case .stopRun(let node, let run):
                guard await ledger.workingState().nodes[node]?.activeRun?.run == run else {
                    throw RequestUnavailable("Run \(run) is no longer active. Check its latest status.")
                }
                try await simulation.reconciler.stopRun(run, by: person)
                guard await ledger.workingState().nodes[node]?.activeRun?.run != run else {
                    throw RequestUnavailable("This harness no longer owns run \(run). Refresh its status before retrying.")
                }
            case .stopPreview(let run):
                try await simulation.reconciler.stopRun(run, by: person)
            case .rescan:
                guard !view.isScanning else { throw RequestUnavailable("A scan is already running.") }
                view.isScanning = true
                defer { view.isScanning = false }
                try await simulation.workspace.prepare()
                let scan = await ReadinessScanner().scan(simulation.workspace.repoDirectory, harness: harness,
                                                        baseline: await ledger.workingState().baseline)
                try await ledger.record(scan.scan, by: actor)
            case .baseline:
                guard !view.isRunningBaseline else { throw RequestUnavailable("A baseline is already running.") }
                view.isRunningBaseline = true
                defer { view.isRunningBaseline = false }
                try await simulation.workspace.prepare()
                let commit = try await simulation.workspace.localMainTip()
                let baseline = await BaselineRunner(storage: directory).run(
                    commit: commit, repo: simulation.workspace.repoDirectory) { source in
                        try await simulation.workspace.prepareBuild(in: source)
                        return await SwiftPMCheckRunner().runChecks(in: source, only: nil)
                    }
                guard self.simulation === simulation, !lifecycle.isShutDown else {
                    throw RequestUnavailable("The simulator changed while the baseline was running. Run it again.")
                }
                try await ledger.record(baseline, by: actor)
            case .verifyChain:
                return .result(try JSONEncoder().encode(await ledger.verifyChain()))
            case .named, .changeSettings:
                return .rejected("This command isn't a simulator operation.")
            }
            return .result(Data())
        } catch {
            return .rejected(error.localizedDescription)
        }
    }

    private func refreshCurrentWorkflow() async {
        do {
            view.currentWorkflowSettings = try await simulation.reconciler.currentWorkflowSettings()
        } catch {
            view.currentWorkflowSettings = nil
            let message = "Couldn't compare pinned workflow settings: \(error)"
            if !view.activity.contains(message) { view.activity.insert(message, at: 0) }
        }
    }
}
