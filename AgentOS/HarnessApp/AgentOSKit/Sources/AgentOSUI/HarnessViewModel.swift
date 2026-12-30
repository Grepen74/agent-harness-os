import AgentOSCore
import Foundation
import Observation

/// Window-local operations, plus compatibility for panes hosted without a client connection.
@MainActor
public protocol HarnessActions: AnyObject {
    func stopRun(node: NodeID, run: RunID, by person: String) async
    /// Stops a running preview (no node owns it); its ticket is told.
    func stopPreview(run: RunID, by person: String) async
    func addLabel(_ name: String, to key: String) async
    func removeLabel(_ name: String, from key: String) async
    func comment(_ text: String, on key: String) async
    func createTicket(title: String, description: String, criteria: [String], blockedBy: [String]) async
    func edit(_ key: String, title: String, description: String, criteria: [String], blockedBy: [String]) async
    func verifyChain() async
    /// Demo only (shown when `offersLedgerDemo` is set).
    func tamperWithLedger() async
    func restoreLedger() async
    /// Moves the records after the ledger's intact first part aside, after a person confirmed it.
    func cutBackLedger() async
    /// Takes the repo over from the harness on another Mac that holds its lease, after a person confirmed it.
    func takeOverRun() async
    /// Runs the configured checks on the default branch (policy pane).
    func runBaseline() async
    /// Runs the readiness scan again (findings pane).
    func rescan() async
    func open(_ path: String)
    /// Opens the repo config in your checkout, writing the draft there first if there's none (policy pane).
    func openRepoConfig()

    // Watching agents work (all optional)
    /// The node's working copy, if it has one right now.
    func worktree(of node: NodeID) -> URL?
    /// The run's own output file (see `AgentLog`), if it has one.
    func agentLog(of node: NodeID, run: RunID) -> URL?
    /// What the node's working copy changed so far, committed or not.
    func changes(of node: NodeID) async -> String
    func reveal(_ url: URL)
    func openInXcode(_ url: URL)
}

extension HarnessActions {
    public func stopRun(node: NodeID, run: RunID, by person: String) async {}
    public func addLabel(_ name: String, to key: String) async {}
    public func removeLabel(_ name: String, from key: String) async {}
    public func comment(_ text: String, on key: String) async {}
    public func createTicket(title: String, description: String, criteria: [String], blockedBy: [String]) async {}
    public func edit(_ key: String, title: String, description: String, criteria: [String], blockedBy: [String]) async {}
    public func verifyChain() async {}
    public func stopPreview(run: RunID, by person: String) async {}
    public func tamperWithLedger() async {}
    public func restoreLedger() async {}
    public func cutBackLedger() async {}
    public func takeOverRun() async {}
    public func rescan() async {}
    public func runBaseline() async {}
    public func openRepoConfig() {}
    public func worktree(of node: NodeID) -> URL? { nil }
    public func agentLog(of node: NodeID, run: RunID) -> URL? { nil }
    public func changes(of node: NodeID) async -> String { "" }
    public func reveal(_ url: URL) {}
    public func openInXcode(_ url: URL) {}
}

/// SwiftUI state for the harness client, including window-local display state and tracker actions.
@Observable @MainActor
public final class HarnessViewModel {
    public var tickets: [Ticket] = []
    public var state = WorkingState()
    public var selectedNodeID: NodeID?
    public var workStageFilterID: String?
    public var processSelection: ProcessSelection?
    public let ledgerPage = LedgerPageModel()
    private var historyRecords: [RecordedEvent] = []
    private var recordsByNode: [NodeID: [RecordedEvent]] = [:]
    private var indexedHistory: LedgerHistorySnapshot?
    @ObservationIgnored private var historyRefreshID = UUID()
    public var records: [RecordedEvent] {
        get { historyRecords }
        set {
            historyRefreshID = UUID()
            indexedHistory = nil
            historyRecords = newValue
            recordsByNode = [:]
            for record in newValue {
                if let node = record.event.node { recordsByNode[node, default: []].append(record) }
            }
        }
    }
    public var chain: ChainReport?
    public var activity: [String] = []
    public var requestRejection: String?
    /// The human using the app, as shown in the tracker.
    public var you = "Alice"
    /// Signals the policy offers; the label menu shows only these.
    public var signals: [HarnessCommand] = HarnessCommand.allCases
    /// Extra labels for the label menu, e.g. the simulator's "make agents misbehave" labels.
    public var extraLabels: (title: String, names: [String])?
    /// Shows the tamper and restore buttons in the ledger pane.
    public var offersLedgerDemo = false
    /// Shows "Cut back to intact part…" in the ledger pane when the chain is broken (real repos).
    public var offersLedgerCutBack = false
    /// The latest round's safe stop (recorded or not: a broken chain takes no records); Needs attention shows it
    /// before an older recorded one. Nil after a round without a safe stop and when the ledger is replaced.
    public var unrecordedSafeStop: String?
    /// The safe stop to show: this session's latest, else the one recorded in the ledger.
    public var safeStop: String? { unrecordedSafeStop ?? state.safeStop }
    /// Run stopped because the harness on another Mac runs this repo: Needs attention offers taking it over.
    public var offersRunTakeOver = false
    /// The latest readiness scan of the repo, for the findings pane.
    public var readiness: ReadinessScan?
    public var isScanning = false
    /// What applies to the repo, the config the checks come from, and a draft if it has none (policy pane).
    public var policy: EffectivePolicy?
    public var currentWorkflowSettings: RequirementWorkflowSettings?
    public var config: RepoConfig?
    public var configDraft: String?
    public private(set) var repoConfigOverrideSnippet: String?
    public private(set) var repoConfigFileError: String?

    public var repoConfigOverrideInstructions: String? {
        guard repoConfigOverrideSnippet != nil else { return nil }
        let branch = readiness?.branch ?? "the default branch"
        if config != nil {
            return "Merge this fragment into \(RepoConfig.path), preserving existing sibling keys. "
                + "Commit on \(branch), then rescan. The harness does not edit the file."
        }
        return "Included in the creation draft below. Choose Create \(RepoConfig.path), check the file, "
            + "commit on \(branch), then rescan."
    }

    public var configDraftExplanation: String? {
        guard config == nil, let configDraft else { return nil }
        do {
            _ = try RepoConfig.parse(configDraft)
            return nil
        } catch {
            return "This draft cannot load yet: \(error). A test.command is required before successful loading. "
                + "Add your repository's test command before committing and rescanning."
        }
    }

    public var isRunningBaseline = false
    public weak var actions: (any HarnessActions)?
    public var isRunning: Bool { state.isRunning }
    public internal(set) var settings: HarnessSettings?
    @ObservationIgnored var connection: (any HarnessClientConnection)?
    @ObservationIgnored var ticketActions: (any HarnessTicketActions)?
    @ObservationIgnored var connectionID = UUID()

    public init() {}

    public func refreshLedger(from source: any LedgerPageSource) async {
        await ledgerPage.refresh(from: source)
    }

    public func ledgerNodeLabel(_ node: NodeID) -> String {
        state.nodes[node]?.displayName ?? node
    }

    func appendHistory(_ records: [RecordedEvent]) {
        guard !records.isEmpty else { return }
        historyRefreshID = UUID()
        if let indexedHistory {
            recordsByNode = [:]
            for node in Set(historyRecords.compactMap(\.event.node)) {
                recordsByNode[node] = indexedHistory.records(for: node)
            }
            self.indexedHistory = nil
        }
        historyRecords.append(contentsOf: records)
        for record in records {
            if let node = record.event.node { recordsByNode[node, default: []].append(record) }
        }
    }

    /// Refreshes complete history independently of any collection used to page the ledger pane.
    public func refreshHistory(from ledger: Ledger) async {
        await refreshHistory { await ledger.historySnapshot() }
    }

    func refreshHistory(readSnapshot: () async -> LedgerHistorySnapshot) async {
        let refreshID = UUID()
        historyRefreshID = refreshID
        let snapshot = await readSnapshot()
        guard historyRefreshID == refreshID else { return }
        historyRecords = snapshot.records
        indexedHistory = snapshot
        recordsByNode = [:]
    }

    public func records(for node: NodeID) -> [RecordedEvent] {
        indexedHistory?.records(for: node) ?? recordsByNode[node] ?? []
    }

    public func ticket(_ key: String?) -> Ticket? { tickets.first { $0.key == key } }

    public func canStopRun(node: NodeID, run: RunID) -> Bool {
        state.nodes[node]?.activeRun?.run == run
    }

    public func stopRun(node: NodeID, run: RunID) async {
        if connection != nil {
            await send(.stopRun(node: node, run: run))
            return
        }
        guard canStopRun(node: node, run: run) else { return }
        await actions?.stopRun(node: node, run: run, by: you)
    }

    public func canStopPreview(run: RunID) -> Bool {
        state.runningPreviews.values.contains { $0.run == run }
    }

    public func stopPreview(run: RunID) async {
        if connection != nil {
            await send(.stopPreview(run: run))
            return
        }
        guard canStopPreview(run: run) else { return }
        await actions?.stopPreview(run: run, by: you)
    }

    public func addLabel(_ name: String, to key: String) async {
        if await mutateTicket({ await $0.addLabel(name, to: key, by: .human(self.you)) }) { return }
        await actions?.addLabel(name, to: key)
    }
    public func removeLabel(_ name: String, from key: String) async {
        if await mutateTicket({ await $0.removeLabel(name, from: key) }) { return }
        await actions?.removeLabel(name, from: key)
    }
    public func comment(_ text: String, on key: String) async {
        if await mutateTicket({ await $0.addComment(text, to: key, by: .human(self.you)) }) { return }
        await actions?.comment(text, on: key)
    }
    public func createTicket(title: String, description: String, criteria: [String], blockedBy: [String]) async {
        if await mutateTicket({
            _ = await $0.newTicket(title: title, description: description, acceptanceCriteria: criteria,
                                   blockedBy: blockedBy, by: .human(self.you))
        }) { return }
        await actions?.createTicket(title: title, description: description, criteria: criteria, blockedBy: blockedBy)
    }
    public func edit(_ key: String, title: String, description: String, criteria: [String], blockedBy: [String]) async {
        if await mutateTicket({
            await $0.edit(key, title: title, description: description, acceptanceCriteria: criteria, blockedBy: blockedBy)
        }) { return }
        await actions?.edit(key, title: title, description: description, criteria: criteria, blockedBy: blockedBy)
    }
    public func verifyChain() async {
        if connection != nil { await send(.verifyChain) }
        else { await actions?.verifyChain() }
    }
    func tamper() async { await actions?.tamperWithLedger() }
    func restoreLedger() async { await actions?.restoreLedger() }
    func cutBackLedger() async { await actions?.cutBackLedger() }
    func takeOverRun() async { await actions?.takeOverRun() }
    public func rescan() async {
        if connection != nil { await send(.rescan) }
        else { await actions?.rescan() }
    }
    public func runBaseline() async {
        if connection != nil { await send(.baseline) }
        else { await actions?.runBaseline() }
    }
    func open(_ path: String) { actions?.open(path) }
    public func openRepoConfig() { actions?.openRepoConfig() }

    /// Updates only the displayed draft or merge snippet, never the loaded config or checkout.
    public func selectRepoConfigOverride(_ fragment: String) throws {
        let override = try Self.configObject(fragment)
        let snippet = try Self.configJSON(override)
        if config == nil {
            let draft = try configDraft.map(Self.configObject) ?? [:]
            configDraft = try Self.configJSON(Self.merging(override, into: draft))
        }
        repoConfigOverrideSnippet = snippet
    }

    /// The explicit create/open boundary. Preparation belongs to the adapter supplied by the app.
    public func openRepoConfig(prepare: (String?) throws -> URL, open: (URL) -> Void) {
        do {
            let file = try prepare(configDraft)
            repoConfigFileError = nil
            open(file)
        } catch {
            repoConfigFileError = "Couldn't create or open \(RepoConfig.path): \(error)"
        }
    }

    private static func configObject(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt, userInfo: [
                NSLocalizedDescriptionKey: "Repo config drafts and override fragments must be JSON objects."
            ])
        }
        return object
    }

    private static func configJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func merging(_ override: [String: Any], into draft: [String: Any]) -> [String: Any] {
        draft.merging(override) { existing, selected in
            if let existing = existing as? [String: Any], let selected = selected as? [String: Any] {
                return merging(selected, into: existing)
            }
            return selected
        }
    }
    func worktree(of node: NodeID) -> URL? { actions?.worktree(of: node) }
    func agentLog(of node: NodeID, run: RunID) -> URL? { actions?.agentLog(of: node, run: run) }
    func changes(of node: NodeID) async -> String { await actions?.changes(of: node) ?? "" }
    func reveal(_ url: URL) { actions?.reveal(url) }
    func openInXcode(_ url: URL) { actions?.openInXcode(url) }
}
