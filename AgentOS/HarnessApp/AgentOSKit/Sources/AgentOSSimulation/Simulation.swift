import AgentOSAdapters
import AgentOSCore
import Foundation

/// Wires the pieces together: one tracker, one ledger, one external system, one workspace and one
/// reconciler, all stored under a single directory so the whole simulation survives restarts.
///
///     <directory>/ledger.jsonl    the ledger (one JSON record per line, hash-chained)
///     <directory>/tracker.json    the local tracker (what humans see)
///     <directory>/external.json   the mock "other team's" system
///     <directory>/workspace/      the product's git monorepo, one working copy per leaf, check logs
public final class Simulation: Sendable {
    public let directory: URL
    private let ledgerStore: FileLedgerStore
    public let ledger: Ledger
    public let tracker: LocalTracker
    public let external: MockExternalSystem
    public let workspace: SimulationWorkspace
    public let reconciler: Reconciler

    public init(directory: URL, team: AgentTeam = .scripted, checks: any CheckRunner = SwiftPMCheckRunner(),
                policy: Policy = Policy()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        ledgerStore = FileLedgerStore(fileURL: directory.appending(path: "ledger.jsonl"))
        ledger = try Ledger(store: ledgerStore)
        tracker = LocalTracker(store: FileTicketStore(fileURL: directory.appending(path: "tracker.json")))
        external = MockExternalSystem(fileURL: directory.appending(path: "external.json"))
        workspace = SimulationWorkspace(root: directory.appending(path: "workspace"))
        let preflight: any AcceptanceTestPreflight = policy.pipeline == .singleOwner
            ? SwiftAcceptanceTestPreflight() : SkippedAcceptanceTestPreflight()
        reconciler = Reconciler(
            ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker), external: external,
            workspace: workspace, artifacts: FileArtifactStore(directory: workspace.artifactsDirectory),
            checks: checks, team: team, policy: policy, acceptanceTestPreflight: preflight)
    }

    /// Demo: edits one stored ledger record behind the harness's back. Serialized with appends.
    public func tamperWithLedgerForDemo() async throws {
        let store = ledgerStore
        try await ledger.exclusively { try store.tamperForDemo() }
    }

    /// Demo: puts back the ledger file saved before tampering. Returns false if there is nothing to restore.
    /// Open a new `Simulation` afterwards so memory matches the restored file.
    public func restoreLedgerAfterTamperDemo() async throws -> Bool {
        let store = ledgerStore
        return try await ledger.exclusively { try store.restoreAfterTamperDemo() }
    }

    /// One reconciler round that waits for the steps it starts, so every step has finished when it returns.
    @discardableResult
    public func step() async -> RoundReport { await reconciler.runRound(waitForAgents: true) }

    /// Rounds that each wait for the agents they start, until nothing more happens without a human (or `maxRounds`
    /// is reached): unlike `runUntilIdle`, all started work has finished when this returns.
    @discardableResult
    public func runUntilFinished(maxRounds: Int = 50) async -> [RoundReport] {
        var reports: [RoundReport] = []
        for _ in 0..<maxRounds {
            let report = await reconciler.runRound(waitForAgents: true)
            reports.append(report)
            if report.isIdle || report.safeStop != nil { break }
        }
        return reports
    }

    /// Rounds that don't wait for the steps they start, until nothing more happens without a human (or `maxRounds`
    /// is reached). A round with no new actions while steps are running isn't idle: the next round follows after
    /// `pause`.
    @discardableResult
    public func runUntilIdle(maxRounds: Int = 50, pause: Duration = .milliseconds(100),
                             onRound: (@Sendable (RoundReport) -> Void)? = nil) async -> [RoundReport] {
        var reports: [RoundReport] = []
        for round in 0..<maxRounds {
            let report = await reconciler.runRound()
            reports.append(report)
            onRound?(report)
            if report.isIdle || report.safeStop != nil { break }
            if report.actions.isEmpty, round < maxRounds - 1 { try? await Task.sleep(for: pause) }
        }
        return reports
    }

    /// Demo content (doc 08): an epic whose leaves overlap in the components they touch and depend on
    /// another team's API, a ticket that isn't ready yet, and a later ticket that contradicts the first.
    /// The `[A, B]` suffix tells the scripted decomposer which components a criterion touches.
    public func loadDemo(by person: String = "Alice") async {
        await external.add(key: "BACKEND-42", title: "Weather API v2 endpoint", owner: "Backend team")
        await tracker.createTicket(
            title: "Weather widget",
            description: "Users want to see today's weather at a glance on the home screen.",
            acceptanceCriteria: [
                "Temperature unit: Celsius [WeatherService, WeatherUI]",
                "Shows an icon matching the weather condition [WeatherUI]",
                "Fetches the forecast from BACKEND-42 [WeatherAPIClient, WeatherService]",
            ],
            blockedBy: ["BACKEND-42"], by: .human(person))
        await tracker.createTicket(
            title: "Dark mode", description: "Someone mentioned dark mode in a meeting.",
            acceptanceCriteria: [], by: .human(person))
    }

    /// A second team's ticket that silently contradicts "Temperature unit: Celsius" (doc 08 §5).
    @discardableResult
    public func loadConflictingTicket(by person: String = "Bob") async -> String {
        await tracker.createTicket(
            title: "Trip mode for US travel",
            description: "Travellers to the US want the widget to feel local.",
            acceptanceCriteria: [
                "Temperature unit: Fahrenheit [WeatherService]",
                "Shows the destination city name [WeatherUI]",
            ],
            by: .human(person)).key
    }

    /// Text tree of the work, for the CLI and for quick inspection (doc 06).
    public func treeDescription() async -> String {
        let state = await ledger.workingState()
        var lines: [String] = []
        func walk(_ node: NodeState, depth: Int) {
            var flags = node.flags.keys.map(\.rawValue).sorted().map { " ⚑\($0)" }.joined()
            if let run = node.activeRun { flags += " ⏳\(run.role.rawValue)" }
            if node.reworks > 0 { flags += " ♻️\(node.reworks)" }
            let icon = node.phase == .proven ? "✅" : "•"
            lines.append(String(repeating: "   ", count: depth) +
                "\(icon) \(node.ticket) \(node.spec.title) [\(node.phase.rawValue)]\(flags)")
            for child in node.children.compactMap({ state.nodes[$0] }) { walk(child, depth: depth + 1) }
        }
        for root in state.roots { walk(root, depth: 0) }
        return lines.isEmpty ? "(no work nodes yet)" : lines.joined(separator: "\n")
    }

    /// Deletes everything in the simulation directory. Create a new `Simulation` afterwards.
    public static func reset(directory: URL) throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}
