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
    var isRunning = false
    var isBusy = false
    /// Shown only for rounds that take noticeable time, so fast idle rounds don't make the toolbar flicker.
    var showsActivity = false
    var agentMode = AgentMode.scripted { didSet { Task { await applyAgentMode() } } }
    var you: String { view.you }
    /// Owns Run and the simulation's agents across rounds: pausing, draining before a reset or restore, quitting.
    @ObservationIgnored private let lifecycle: HarnessLifecycleController
    @ObservationIgnored private let follower = LedgerFollower()
    @ObservationIgnored private let ledgerSession: HarnessLedgerSession

    init() {
        directory = URL.applicationSupportDirectory.appending(path: "AgentOSSimulator")
        let simulation = Self.open(directory)
        self.simulation = simulation
        ledgerSession = HarnessLedgerSession(view: view, source: simulation.ledger)
        lifecycle = HarnessLifecycleController(reconciler: simulation.reconciler, interval: .seconds(1))
        view.actions = self
        lifecycle.runStep = { [weak self] in await self?.step() }
        HarnessLifecycle.simulators.add(self)
        view.offersLedgerDemo = true
        view.extraLabels = ("Simulation (make agents misbehave)", ["sim:fail-once", "sim:always-fail", "sim:stuck", "sim:ask", "sim:assume"])
        followLedger()
        Task { await refresh() }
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
        log(report)
        await refresh()
    }

    /// Run = the always-on service: a round about every second (production: woken by events too). Pause leaves
    /// running agents working.
    func setRunning(_ running: Bool) {
        lifecycle.setRunning(running)
        isRunning = lifecycle.isRunning
    }

    /// Drains the simulation (Run, a round under way and every agent it started), then replaces it, so nothing
    /// from the old one writes to files being reset or restored.
    private func replaceSimulation(_ body: () async throws -> Void) async {
        do { try await lifecycle.replaceSession { try await body(); return simulation.reconciler } }
        catch { view.activity.insert("⛔️ \(error)", at: 0) }
        isRunning = false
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
            setRunning(false)
        }
        let time = Date.now.formatted(date: .omitted, time: .standard)
        view.activity.insert(contentsOf: report.actions.map { "\(time)  \($0)" }, at: 0)
        view.activity = Array(view.activity.prefix(300))
    }

    // MARK: Human actions in the tracker / other system

    func addLabel(_ name: String, to key: String) async { await simulation.tracker.addLabel(name, to: key, by: human); await refresh() }
    func removeLabel(_ name: String, from key: String) async { await simulation.tracker.removeLabel(name, from: key); await refresh() }
    func comment(_ text: String, on key: String) async { await simulation.tracker.addComment(text, to: key, by: human); await refresh() }

    func createTicket(title: String, description: String, criteria: [String], blockedBy: [String]) async {
        await simulation.tracker.createTicket(title: title, description: description, acceptanceCriteria: criteria,
                                              blockedBy: blockedBy, by: human)
        await refresh()
    }

    func edit(_ key: String, title: String, description: String, criteria: [String], blockedBy: [String]) async {
        await simulation.tracker.edit(key, title: title, description: description, acceptanceCriteria: criteria, blockedBy: blockedBy)
        await refresh()
    }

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
        guard restored else { return }
        await ledgerSession.restore(from: simulation.ledger)
        view.activity.insert("🧑‍🔧 Ledger restored from the copy taken before the tamper.", at: 0)
        await reopened()
        await verifyChain()
    }

    // MARK: Lifecycle

    func stopRun(node: NodeID, run: RunID, by person: String) async {
        guard await simulation.ledger.workingState().nodes[node]?.activeRun?.run == run else { return }
        do { try await simulation.reconciler.stopRun(run, by: person) }
        catch { view.activity.insert("Couldn't stop \(run): \(error)", at: 0) }
        await refresh()
    }

    func stopPreview(run: RunID, by person: String) async {
        do { try await simulation.reconciler.stopRun(run, by: person) }
        catch { view.activity.insert("Couldn't stop \(run): \(error)", at: 0) }
        await refresh()
    }

    func shutdown(reason: String) async {
        await lifecycle.shutdown(reason: reason)
        isRunning = false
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
        await ledgerSession.reset(to: simulation.ledger)
        await applyAgentMode()
        await refresh()
    }

    /// Like restarting the harness process: reload everything from disk and reclaim unfinished runs.
    func restartHarness() async {
        await replaceSimulation { simulation = Self.open(directory) }
        await ledgerSession.restart(from: simulation.ledger)
        await reopened()
    }

    private func reopened() async {
        followLedger()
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
        view.tickets = await simulation.tracker.tickets()
        await ledgerSession.refresh()
        view.signals = HarnessCommand.allCases.filter(simulation.reconciler.policy.allowedSignals.contains)
        if view.currentWorkflowSettings == nil { await refreshCurrentWorkflow() }
        externalItems = await simulation.external.items()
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
