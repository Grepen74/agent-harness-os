// API contract: LeafTestLayout is Codable with .ticket/.feature; RepoConfig.LeafTests.layout
// preserves the optional raw config string. EffectivePolicy.resolve supplies Policy.leafTestLayout
// and a sourced layout setting. EventKind.leafTestLayoutChosen(layout:) records the first choice;
// NodeState.leafTestLayout and AgentTask.leafTestLayout expose that durable choice, defaulting to
// .ticket for older nodes/tasks. No feature-folder placement or ownership behavior is required here.
// AC6's simulator build and existing-suite success are build/review checks, not source-text tests.

@testable import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import AgentOSUI
import Foundation
import Testing
@testable import AgentOSAdapters

@Suite(.serialized)
struct GH_80Tests {
    @Test("AC1: both explicit layouts survive config parsing and are repo-sourced",
          arguments: ["ticket", "feature"])
    func explicitLayoutsAreAcceptedAndPreserved(raw: String) throws {
        let config = try RepoConfig.parse(Self.configJSON(raw)).config
        #expect(config.leafTests?.layout == raw)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(config.json.utf8)) as? [String: Any])
        let leafTests = try #require(saved["leafTests"] as? [String: Any])
        #expect(leafTests["layout"] as? String == raw)
        let assessment = Self.assessment(raw)
        #expect(!assessment.findings.contains { $0.severity == .blocker })
        #expect(assessment.policy.policy.leafTestLayout.rawValue == raw)
        let row = try Self.layoutSetting(assessment.policy)
        #expect(row.value == raw)
        #expect(row.source == .repo, "An explicit ticket value is repo-sourced too.")
    }

    @Test("AC1: absent layout uses the harness ticket default, including older configs")
    func omittedLayoutIsTicketAndHarnessSourced() throws {
        for config in [nil, try RepoConfig.parse(Self.configJSON(nil)).config,
                       RepoConfig(test: .init(command: "swift test"))] {
            let policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: config, defaultBranch: "main")
            #expect(policy.policy.leafTestLayout == .ticket)
            let row = try Self.layoutSetting(policy)
            #expect(row.value == "ticket")
            #expect(row.source == .harness)
        }
    }

    @MainActor
    @Test("AC1: the Policy pane displays the effective layout and its actual source",
          arguments: [Optional<String>.none, "ticket", "feature"])
    func policyPaneShowsLayoutAndProvenance(raw: String?) throws {
        var policy = Self.assessment(raw).policy
        let row = try Self.layoutSetting(policy)
        policy.settings = [row]
        let text = try Self.policyText(policy)
        #expect(RenderedUI.shows(row.name, in: text), "\(text)")
        #expect(Self.hasLine(raw ?? "ticket", in: text), "Missing effective layout:\n\(text)")
        #expect(Self.hasSource(raw == nil ? "harness" : "repo", row: row.name, in: text),
                "The source must belong to this setting, not the pane header:\n\(text)")
    }

    @Test("AC2: unknown layout blocks readiness, names the invalid and allowed values, and falls back",
          arguments: ["behaviour", "", "Feature"])
    func invalidLayoutIsABlockerButEffectiveLayoutStaysTicket(raw: String) throws {
        let result = Self.assessment(raw)
        let blocker = try #require(result.findings.first {
            $0.severity == .blocker && ($0.title + " " + $0.detail).localizedCaseInsensitiveContains("layout")
        })
        let explanation = blocker.title + " " + blocker.detail + " " + (blocker.suggestion ?? "")
        #expect(explanation.contains("ticket"))
        #expect(explanation.contains("feature"))
        if !raw.isEmpty {
            #expect(explanation.contains(raw))
        } else {
            #expect(explanation.contains("\"\"") || explanation.contains("''")
                    || explanation.localizedCaseInsensitiveContains("empty"),
                    "The empty invalid value must be identifiable.")
        }
        #expect(!ReadinessScan(branch: "main", commit: "base", findings: result.findings).isReady)
        #expect(result.policy.policy.leafTestLayout == .ticket)
        #expect(try Self.layoutSetting(result.policy).value == "ticket")
    }

    @Test("AC3: each node records its layout before the first test author observes its task",
          arguments: ["ticket", "feature"])
    func firstAuthorRunDurablyRecordsTheEffectiveLayout(raw: String) async throws {
        try await Self.withFixture { f in
            try await f.seed()
            #expect(try await Self.choices(in: f.ledger, node: f.leafID).isEmpty)
            let reconciler = f.reconciler(raw)
            try await f.authorOnce(reconciler)
            let observed = try #require(await f.author.observations.first)
            #expect(observed.taskLayout.rawValue == raw)
            #expect(observed.nodeLayout.rawValue == raw)
            #expect(observed.choices.map(\.rawValue) == [raw],
                    "The layout must already be in the ledger when the agent enters.")
            #expect(observed.claimed, "The fixture must exercise a real test-author claim.")
            #expect(try await Self.choices(in: f.ledger, node: f.leafID).map(\.rawValue) == [raw])
            #expect(await f.ledger.workingState().nodes[f.leafID]?.leafTestLayout.rawValue == raw)
            #expect(await f.ledger.verifyChain().isIntact)
        }
    }

    @Test("AC3: a setting changed before authoring is read at the first run, not at node creation")
    func anUnstartedNodeChoosesWhenAuthoringActuallyStarts() async throws {
        try await Self.withFixture { f in
            try await f.seed()
            _ = f.reconciler("ticket")
            #expect(try await Self.choices(in: f.ledger, node: f.leafID).isEmpty)
            try await f.authorOnce(f.reconciler("feature"))
            #expect(await f.author.observations.map(\.taskLayout) == [.feature])
            #expect(try await Self.choices(in: f.ledger, node: f.leafID) == [.feature])
        }
    }

    @Test("AC4: retries, preflight returns, both review returns and retest keep the first choice",
          arguments: ReturnPath.allCases, ["ticket", "feature"])
    func returningTestsNeverSelectsANewLayout(path: ReturnPath, initial: String) async throws {
        try await Self.withFixture { f in
            try await f.seed()
            await f.author.failNext(path == .failedRun)
            await f.preflight.rejectNext(path == .preflight)
            await f.reviewer.rejectNext(path == .acceptanceReview)
            let first = f.reconciler(initial, withReview: path == .acceptanceReview)
            try await f.authorOnce(first)
            switch path {
            case .failedRun:
                #expect(await f.ledger.workingState().nodes[f.leafID]?.failedAttempts == 1)
            case .preflight:
                #expect(await f.ledger.records(for: f.leafID).contains {
                    if case .acceptanceTestPreflightFailed = $0.event.kind { return true }
                    return false
                })
            case .acceptanceReview:
                #expect(await f.reviewer.calls == 1)
                #expect(await f.ledger.workingState().nodes[f.leafID]?.phase == .specified)
            case .changeReview:
                try await f.returnFromChangeReview(first)
            case .retest:
                #expect(await f.ledger.workingState().nodes[f.leafID]?.phase == .ready)
            }
            await first.shutdown(reason: "GH-80 settings changed")
            let changed = f.reconciler(initial == "ticket" ? "feature" : "ticket")
            if path == .failedRun || path == .retest {
                try await f.record([.flagSet(.escalated, reason: "A person must retry or rewrite the tests")])
                await f.tracker.request(path == .retest ? .retest : .retry, on: f.leafKey)
                try await f.settle(changed)
                #expect(await f.ledger.records(for: f.leafID).contains {
                    if case .signalAccepted(_, let command, _) = $0.event.kind {
                        return command == (path == .retest ? .retest : .retry)
                    }
                    return false
                }, "Exercise the actual human signal rather than simulating its state changes.")
            } else {
                try await f.authorOnce(changed)
            }
            let observations = await f.author.observations
            #expect(observations.count == 2)
            #expect(observations.map { $0.taskLayout.rawValue } == [initial, initial])
            #expect(observations.map { $0.nodeLayout.rawValue } == [initial, initial])
            #expect(try await Self.choices(in: f.ledger, node: f.leafID).map(\.rawValue) == [initial],
                    "No retry or return path may append a replacement choice.")
        }
    }

    @Test("AC4: reopening the on-disk ledger keeps the layout despite a changed config",
          arguments: ["ticket", "feature"])
    func ledgerReplayAndRetriedAuthorUseTheOriginalLayout(initial: String) async throws {
        try await Self.withFixture { f in
            try await f.seed()
            let first = f.reconciler(initial)
            try await f.authorOnce(first)
            await first.shutdown(reason: "GH-80 app restart")
            let originalHashes = await f.ledger.allRecords().map(\.hash)
            let reopened = try Ledger(store: FileLedgerStore(fileURL: f.ledgerURL))
            #expect(await reopened.verifyChain().isIntact)
            #expect(await reopened.allRecords().map(\.hash) == originalHashes)
            #expect(await reopened.workingState().nodes[f.leafID]?.leafTestLayout.rawValue == initial)
            let restarted = f.reconciler(initial == "ticket" ? "feature" : "ticket", ledger: reopened)
            _ = await restarted.recoverAfterRestart()
            try await f.record([.phaseChanged(to: .specified)], in: reopened)
            try await f.authorOnce(restarted, ledger: reopened)
            #expect(await f.author.observations.map { $0.taskLayout.rawValue } == [initial, initial])
            #expect(try await Self.choices(in: reopened, node: f.leafID).map(\.rawValue) == [initial])
            #expect(await reopened.verifyChain().isIntact)
        }
    }

    @Test("AC5: a pre-change ledger verifies unchanged and replays its existing state with ticket layout")
    func historicalLedgerKeepsItsHashChainAndWorkingState() async throws {
        try await Self.withFixture { f in
            let records = try Self.historicalRecords()
            let store = FileLedgerStore(fileURL: f.ledgerURL)
            try store.append(records)
            let ledger = try Ledger(store: store)
            #expect(await ledger.verifyChain().isIntact)
            #expect(await ledger.allRecords().map(\.hash) == records.map(\.hash))
            let state = await ledger.workingState()
            let node = try #require(state.nodes[f.leafID])
            #expect(state.creationOrder == [f.leafID])
            #expect(node.spec.title == "Remember the test layout")
            #expect(node.ticket == f.leafKey)
            #expect(node.phase == .ready)
            #expect(node.gates == [.breakdown])
            #expect(node.testsDigest == "historical-tests")
            #expect(node.activeRun == nil)
            #expect(node.flags[.escalated] == "Please rewrite these tests")
            #expect(state.status(of: node) == "Needs human")
            #expect(node.leafTestLayout == .ticket)
            #expect(try await Self.choices(in: ledger, node: f.leafID).isEmpty)
            let restarted = f.reconciler("feature", ledger: ledger)
            await f.tracker.request(.retest, on: f.leafKey)
            try await f.settle(restarted)
            #expect(await f.author.observations.map(\.taskLayout) == [.ticket],
                    "Old work must not silently opt into feature layout when it is retested.")
            #expect(await ledger.workingState().nodes[f.leafID]?.leafTestLayout == .ticket)
            #expect(await ledger.verifyChain().isIntact)
        }
    }

    @Test("AC6: newly replanned children choose independently; retained children keep their first layout")
    func aReplanDoesNotGiveNewChildrenAnOldSiblingsLayout() async throws {
        try await Self.withFixture { f in
            try await f.seedParent()
            let old = f.reconciler("ticket")
            try await f.breakDown(old)
            let original = await f.ledger.workingState().nodes.values.filter { $0.spec.parent == f.parentID }
            try #require(original.count == 2)
            for child in original { try await f.authorOnce(old, node: child.id) }
            try await f.seedReplanPreview()
            let changed = f.reconciler("feature")
            try await f.breakDown(changed)
            let children = await f.ledger.workingState().nodes.values.filter { $0.spec.parent == f.parentID }
            let kept = try #require(children.first { $0.spec.title == "Keep greeting" })
            let fresh = try #require(children.first { $0.spec.title == "New farewell" })
            #expect(kept.leafTestLayout == .ticket)
            #expect(try await Self.choices(in: f.ledger, node: fresh.id).isEmpty,
                    "A newly created child does not choose at breakdown time.")
            try await f.authorOnce(changed, node: fresh.id)
            #expect(try await Self.choices(in: f.ledger, node: fresh.id) == [.feature])
            #expect(try await Self.choices(in: f.ledger, node: kept.id) == [.ticket])
            #expect(await f.author.observations.last?.taskLayout == .feature)
        }
    }

    @Test("AC6: simulator wiring and its nodes use ticket layout without a repo config")
    func simulatorNodesKeepTicketLayout() async throws {
        try await Self.withFixture { f in
            let simulation = try Simulation(directory: f.root.appending(path: "simulation"))
            #expect(simulation.reconciler.policy.leafTestLayout == .ticket)
            let spec = Self.spec(f.leafID)
            try await simulation.ledger.append([
                LedgerEvent(node: spec.id, by: .human("Test author"), kind: .nodeCreated(spec: spec, ticket: f.leafKey)),
            ])
            #expect(await simulation.ledger.workingState().nodes[spec.id]?.leafTestLayout == .ticket)
            let task = AgentTask(
                spec: spec, run: "simulated", directory: f.root,
                testFolder: simulation.workspace.testFolder(for: spec),
                scratchDirectory: f.root.appending(path: "experiment")
            )
            #expect(task.leafTestLayout == .ticket)
            #expect(await simulation.ledger.verifyChain().isIntact)
        }
    }

    @MainActor
    @Test("Fixture probe: the hidden Policy renderer reads an existing sourced setting")
    func renderingHelperReadsExistingPolicyBehavior() throws {
        var policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: nil, defaultBranch: "main")
        policy.settings = policy.settings.filter { $0.name == "Landing branch" }
        let text = try Self.policyText(policy)
        #expect(RenderedUI.shows("Landing branch", in: text))
        #expect(Self.hasLine("agentos/<ticket key>", in: text))
        #expect(Self.hasSource("harness", row: "Landing branch", in: text))
        #expect(!Self.hasSource("repo", row: "Landing branch", in: text))
    }

    @Test("Fixture probe: an existing author/preflight/reviewer path runs without external commands")
    func authoringHelpersExerciseExistingBehavior() async throws {
        try await Self.withFixture { f in
            try await f.seed()
            try await f.authorOnce(f.reconciler(nil, withReview: true))
            #expect(await f.author.observations.count == 1)
            #expect(await f.author.observations.first?.claimed == true)
            #expect(await f.preflight.calls == 1)
            #expect(await f.reviewer.calls == 1)
            #expect(await f.ledger.workingState().nodes[f.leafID]?.phase == .ready)
        }
    }
}
