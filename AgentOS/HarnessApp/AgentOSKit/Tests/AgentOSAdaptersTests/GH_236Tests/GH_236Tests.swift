// Expected API: RepoConfig.parse and EffectivePolicy.resolve read tiers.floors and feed the
// reconciler and PolicyPane. ChildProposal.tierSignals supplies the estimate.
// EventKind.leafTierRecorded(tier:signals:source:) records the effective tier, the original
// LeafTierSignals and a LeafTierSource of floor or estimate.
// Diff review only: criterion 6 (docs/real-repo-mode.md describes configured and built-in floors).

import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_236Tests {
    @Test
    func matchingRepoGlobsRaiseSplitLeavesWithoutLoweringHigherEstimates() async throws {
        let (_, effective) = try Self.resolve(floors: [
            "Sources/Catalog/**": "high",
            "Sources/Catalog/Models/*.swift": "low",
            "Sources/Archive/*.swift": "medium",
        ])
        let catalog = "Sources/Catalog/Models/Entry.swift"
        let archive = "Sources/Archive/History.swift"
        let neighbor = "Sources/Catalogue/Models/Listing.swift"
        let archivePaths = [archive] + (1...5).map { "Sources/Archive/History\($0).swift" }
        let highEstimate = LeafTierSignals(filesTouched: .high, newContract: .low, designAmbiguity: .low)
        let ledger = try await Self.breakDown([
            Self.proposal("Catalog", paths: [catalog]),
            Self.proposal("Archive", paths: archivePaths, signals: highEstimate),
            Self.proposal("Finder", paths: [neighbor]),
        ], policy: effective.policy)

        try await Self.expectRecord(in: ledger, path: catalog, tier: .high, source: .floor)
        try await Self.expectRecord(in: ledger, path: archive, tier: .high, source: .estimate, signals: highEstimate)
        try await Self.expectRecord(in: ledger, path: neighbor, tier: .low, source: .estimate)
    }

    @Test(arguments: ["CONTRIBUTING-fixture.md", "Rules/Validation.json"])
    func harnessAndRepoProtectedPathsRaiseARootLeaf(path: String) async throws {
        let (_, effective) = try Self.resolve(protectedPaths: ["Rules/*.json"])
        let ledger = try await Self.breakDown([Self.proposal("Rules", paths: [path])], policy: effective.policy)

        try await Self.expectRecord(in: ledger, path: path, tier: .medium, source: .floor)
    }

    @Test(arguments: [
        (".agentos/config.json", LeafTier.medium, LeafTierSource.floor),
        (".agentos/hooks/preflight.json", .medium, .floor),
        (".agentos-backup/hooks/preflight.json", .low, .estimate),
    ])
    func theBuiltInAgentosFloorMatchesAgentosPathsWithoutConfiguredProtection(
        example: (String, LeafTier, LeafTierSource)
    ) async throws {
        let (path, tier, source) = example
        let ledger = try await Self.breakDown([Self.proposal("Configuration", paths: [path])], policy: Policy())

        try await Self.expectRecord(in: ledger, path: path, tier: tier, source: source)
    }

    @Test
    func onlyARaiseChangesTheRecordedSourceAndNeitherFloorChangesEstimatedSignals() async throws {
        let signals = LeafTierSignals(filesTouched: .medium, newContract: .low, designAmbiguity: .medium)
        let path = "Sources/Editor/Note.swift"
        let proposal = Self.proposal("Editor", paths: ["Sources/Editor/Note.txt", path], signals: signals)
        let baseline = try await Self.breakDown([proposal], policy: Policy())
        let (_, equal) = try Self.resolve(floors: ["Sources/Editor/*.swift": "medium"])
        let (_, raising) = try Self.resolve(floors: ["Sources/Editor/*.swift": "high"])
        let sameTier = try await Self.breakDown([proposal], policy: equal.policy)
        let raisedTier = try await Self.breakDown([proposal], policy: raising.policy)

        try await Self.expectRecord(in: baseline, path: path, tier: .medium, source: .estimate, signals: signals)
        try await Self.expectRecord(in: sameTier, path: path, tier: .medium, source: .estimate, signals: signals)
        try await Self.expectRecord(in: raisedTier, path: path, tier: .high, source: .floor, signals: signals)
    }

    @Test
    func anUnknownFloorIsIgnoredWithoutDiscardingAValidNeighbor() async throws {
        let (_, effective) = try Self.resolve(floors: ["Sources/Preview/*.swift": "extreme",
                                                       "Sources/Stable/*.swift": "medium"])
        let preview = "Sources/Preview/Preview.swift"
        let stable = "Sources/Stable/Stable.swift"
        let ledger = try await Self.breakDown([
            Self.proposal("Preview", paths: [preview]),
            Self.proposal("Stable", paths: [stable]),
        ], policy: effective.policy)

        try await Self.expectRecord(in: ledger, path: stable, tier: .medium, source: .floor)
        try await Self.expectRecord(in: ledger, path: preview, tier: .low, source: .estimate)
    }

    @MainActor
    @Test
    func thePolicyPaneShowsABlockerForAnUnknownFloorTier() throws {
        let (config, effective) = try Self.resolve(floors: ["Sources/Preview/*.swift": "extreme"])
        let blocker = try #require(effective.problems.first { finding in
            let message = [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ")
            return finding.severity == .blocker && message.contains("tiers.floors") && message.contains("extreme")
        }, "An unknown tier must produce a blocker identifying tiers.floors and the invalid value.")
        var policy = effective
        policy.settings = policy.settings.filter { setting in
            [setting.name, setting.value, setting.note ?? ""].joined(separator: " ").lowercased().contains("floor")
                || setting.note?.contains("extreme") == true
        }
        let model = HarnessViewModel()
        model.policy = policy
        model.config = config
        model.readiness = ReadinessScan(branch: "main", commit: "base", findings: [blocker])
        let text = try Self.renderPolicy(model)
        #expect(RenderedUI.shows("extreme", in: text), "The Policy pane must show the unknown value:\n\(text)")
        #expect(["unknown", "invalid", "ignored", "blocker", "refused", "not recognized", "unsupported"]
            .contains { RenderedUI.shows($0, in: text) }, "The Policy pane must flag the invalid value:\n\(text)")
    }

    @MainActor
    @Test(arguments: ["low", "medium", "high"])
    func thePolicyPaneShowsTheConfiguredGlobAndTierWithRepoSource(minimum: String) throws {
        let glob = "Sources/Invoices/*.swift"
        let (config, effective) = try Self.resolve(floors: [glob: minimum])
        let row = try #require(effective.settings.first {
            let displayed = "\($0.name) \($0.value)"
            let words = displayed.lowercased().split(whereSeparator: { !$0.isLetter })
            return displayed.contains(glob) && words.contains(Substring(minimum))
        }, "The Policy pane needs an effective setting showing \(glob) and \(minimum).")
        #expect(row.source == .repo)

        var policy = effective
        policy.settings = [row]
        let model = HarnessViewModel()
        model.policy = policy
        model.config = config
        let text = try Self.renderPolicy(model)
        #expect(RenderedUI.shows("Sources/Invoices", in: text), "Missing the configured path:\n\(text)")
        #expect(RenderedUI.shows(minimum, in: text), "Missing the configured minimum:\n\(text)")
        Self.expectRepoBadge(for: row, in: text)
    }

    @MainActor
    private static func renderPolicy(_ model: HarnessViewModel) throws -> String {
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 940, height: 600))
        try #require(RenderedUI.shows("Policy", in: text), "The existing Policy pane must render:\n\(text)")
        return text
    }

    @MainActor
    private static func expectRepoBadge(for row: EffectiveSetting, in text: String) {
        let badge = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == "repo"
        }
        #expect(badge || RenderedUI.shows("\(row.name) repo", in: text),
                "Missing the repo source badge for \(row.name):\n\(text)")
    }

    private static func resolve(floors: [String: String]? = nil, protectedPaths: [String] = []) throws
        -> (RepoConfig, EffectivePolicy) {
        var json: [String: Any] = ["test": ["command": "swift test"], "protectedPaths": protectedPaths]
        if let floors { json["tiers"] = ["floors": floors] }
        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try RepoConfig.parse(String(decoding: data, as: UTF8.self))
        #expect(!parsed.unknownKeys.contains("tiers"), "tiers is a recognized repo config key.")
        return (parsed.config, EffectivePolicy.resolve(harness: HarnessSettings(), repo: parsed.config, defaultBranch: "main"))
    }

    private static func proposal(
        _ title: String, paths: [String],
        signals: LeafTierSignals = LeafTierSignals(filesTouched: .low, newContract: .low, designAmbiguity: .low)
    ) -> ChildProposal {
        var proposal = ChildProposal(title: title, acceptanceCriteria: ["Show the \(title) result."],
                                     touches: [title], predictedPaths: paths)
        proposal.tierSignals = signals
        return proposal
    }

    private static func expectRecord(
        in ledger: Ledger, path: String, tier: LeafTier, source: LeafTierSource, signals: LeafTierSignals? = nil
    ) async throws {
        let state = await ledger.workingState()
        let leaf = try #require(state.nodes.values.first {
            $0.spec.kind == .leaf && $0.spec.predictedPaths.contains(path)
        }, "Breakdown must create a leaf predicting \(path).")
        let records = await ledger.allRecords()
        let recorded = records.compactMap { record -> (LeafTier, LeafTierSignals, LeafTierSource)? in
            guard record.event.node == leaf.id,
                  case let .leafTierRecorded(tier, signals, source) = record.event.kind else { return nil }
            return (tier, signals, source)
        }
        guard let (actualTier, actualSignals, actualSource) = recorded.last else {
            Issue.record("No leafTierRecorded event: expected tier \(tier), source \(source), for \(path).")
            return
        }
        #expect(actualTier == tier, "\(path)")
        #expect(actualSource == source, "\(path)")
        if let signals { #expect(actualSignals == signals, "The original estimate signals must be kept for \(path).") }
    }
}

private extension GH_236Tests {
    static func breakDown(_ proposals: [ChildProposal], policy: Policy) async throws -> Ledger {
        try await withHangGuard("recording tiers at breakdown") {
            let ledger = try Ledger()
            let tracker = BreakdownTracker()
            let services = BreakdownServices(proposals: proposals)
            let reconciler = Reconciler(
                ledger: ledger, tracker: tracker, external: services, workspace: services, artifacts: services,
                checks: services, team: AgentTeam(name: "Tier fixture", decomposer: services,
                                                 testAuthor: services, implementer: services), policy: policy)
            let report = await reconciler.runRound(waitForAgents: true)
            try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
            return ledger
        }
    }

    actor BreakdownTracker: TrackerAdapter {
        private let root = Ticket(key: "ROOT", title: "Show results", description: "People need to see results.",
                                  acceptanceCriteria: ["A person can see a result."], createdBy: .human("Reviewer"))
        private var requested = true
        private var childCount = 0

        func pendingSignals() -> [Signal] {
            requested ? [Signal(ticket: root.key, command: .breakdown, setBy: .human("Reviewer"))] : []
        }
        func ticket(_ key: String) -> Ticket? { key == root.key ? root : nil }
        func consume(_ signal: Signal, reply: String) { requested = false }
        func createChildTicket(parent: String, spec: NodeSpec, by: Participant) throws -> String {
            childCount += 1
            return "CHILD-\(childCount)"
        }
        func comment(on key: String, _ text: String) {}
        func setStatus(of key: String, to status: String) {}
    }

    struct BreakdownServices: Decomposer, Workspace, ExternalDependencySource, ArtifactStore, CheckRunner,
                              TestAuthor, Implementer {
        let proposals: [ChildProposal]

        func proposeChildren(_ request: BreakdownRequest) -> Breakdown { Breakdown(children: proposals) }
        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/\(id)" }
        func worktree(for id: NodeID) -> URL { URL(filePath: #filePath).deletingLastPathComponent().appending(path: id) }
        func createWorktree(for id: NodeID) async throws -> URL { throw unexpected }
        func removeWorktree(for id: NodeID) async throws {}
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { throw unexpected }
        func head(of directory: URL) async throws -> String { throw unexpected }
        func changedFiles(in directory: URL) async throws -> [String] { throw unexpected }
        var testArea: String { "Tests/" }
        func testFolder(for spec: NodeSpec) -> String { "Tests/\(spec.testTarget)" }
        var agentContext: String { "" }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { throw unexpected }
        func abortRebase(_ directory: URL) async throws { throw unexpected }
        func resetForRework(_ directory: URL) async throws { throw unexpected }
        func landOnMain(_ id: NodeID) async throws -> String { throw unexpected }
        func existingComponents() -> [String] { [] }
        func prepareBuild(in directory: URL) async throws { throw unexpected }
        func deliveredKeys() async -> Set<String> { [] }
        func put(named name: String, contents: Data) throws -> StoredArtifact { throw unexpected }
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            Issue.record("A breakdown-only fixture must not run checks.")
            return CheckOutput(passed: false, summary: "Unexpected checks", log: "")
        }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport { throw unexpected }
        func implement(_ task: AgentTask) async throws -> AgentReport { throw unexpected }
        private var unexpected: AgentFailure { AgentFailure("Unexpected non-breakdown operation in tier fixture") }
    }
}
