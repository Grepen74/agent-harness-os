// API: BenchmarkSessionContext accepts and exposes a RunBudget(amount:unit:).
// EventKind.benchmarkSessionStarted persists it, and Reconciler accepts it as
// budget:. EventKind.runUsageRecorded supplies costs by RunCostUnit; PolicyPane
// uses the benchmark and recorded runs from the HarnessViewModel ledger snapshot.
// Review-only AC4: the HarnessApp README and real-repo-mode guide explain budget units.
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_206Tests {
    @Test
    func benchmarkStartPersistsAndSummarizesTheBudgetInItsOwnUnit() async throws {
        let ledger = try Ledger()
        try await ledger.append([Self.benchmarkStart(unit: .usd, amount: 2.5)])

        let store = InMemoryLedgerStore()
        let bytes = Hashing.canonicalJSON(await ledger.allRecords())
        store.append(try Hashing.decoder().decode([RecordedEvent].self, from: bytes))
        let reopened = try Ledger(store: store)
        #expect(await reopened.verifyChain().isIntact)
        let session = try #require(await reopened.workingState().benchmarkSession)
        #expect(session.budget.amount == 2.5)
        #expect(session.budget.unit == .usd)
        let record = try #require(await reopened.allRecords().first)
        guard case .benchmarkSessionStarted = record.event.kind else {
            Issue.record("Expected a persisted benchmark start")
            return
        }
        #expect(record.event.kind.summary.contains("2.5 USD"))
        #expect(!record.event.kind.summary.contains("AI credits"))
    }

    @Test
    func unitlessSessionsAndExistingBenchmarkStartRecordsStillMeanAICredits() async throws {
        let legacySession = """
            {"aiCreditBudget":2.5,"harnessBuild":{"modified":false},"pipelineVariant":"relay","startedBy":"Morgan"}
            """
        let session = try Hashing.decoder().decode(BenchmarkSessionContext.self, from: Data(legacySession.utf8))
        #expect(session.budget.amount == 2.5)
        #expect(session.budget.unit == .aiCredits)

        let store = InMemoryLedgerStore()
        store.append([try Self.legacyBenchmarkStart(sessionJSON: legacySession)])
        let ledger = try Ledger(store: store)
        #expect(await ledger.verifyChain().isIntact, "A new budget field must not invalidate an old record's hash.")
        let replayed = try #require(await ledger.workingState().benchmarkSession)
        #expect(replayed.budget.amount == 2.5)
        #expect(replayed.budget.unit == .aiCredits)
        let record = try #require(await ledger.allRecords().first)
        #expect(record.event.kind.summary.contains("2.5 AI credits"))
    }

    @Test(arguments: BudgetCase.allCases)
    func onlyMatchingCostsStopScheduledAndPreviewRunsAtTheExactBudget(scenario: BudgetCase) async throws {
        let ledger = try Ledger()
        let tracker = GH_172Tests.Tracker()
        let agents = GH_172Tests.Agents()
        let workspace = GH_172Tests.MemoryWorkspace(root: FileManager.default.temporaryDirectory
            .appending(path: "GH206-\(UUID())"))
        let team = AgentTeam(name: "GH-206", decomposer: agents, testAuthor: agents, implementer: agents)
        let runner = Reconciler(
            ledger: ledger, tracker: tracker, external: GH_172Tests.NoExternal(), workspace: workspace,
            artifacts: GH_172Tests.Artifacts(), checks: GH_172Tests.Checks(), team: team,
            budget: RunBudget(amount: 2.5, unit: scenario.unit))

        let past = GH_172Tests.spec("past")
        try await ledger.append([Self.benchmarkStart(unit: scenario.unit, amount: 2.5), Self.created(past)]
            + Self.completedRun("outside-unit", on: past.id, cost: scenario.outsideCost)
            + Self.completedRun("first-charge", on: past.id, cost: scenario.firstCharge)
            + [LedgerEvent(node: past.id, by: .reconciler, kind: .phaseChanged(to: .proven))])
        let before = try await Self.offerWork("before", ledger: ledger, tracker: tracker)
        try await Self.runRound(runner)

        let callsBefore = await agents.calls
        try #require(callsBefore.contains(before.scheduled), "Eligible work should run below the budget in its own unit.")
        let previewNodes = await ledger.allRecords().compactMap { record -> NodeID? in
            guard case .previewStarted(let ticket, let node, _) = record.event.kind,
                  ticket == before.preview else { return nil }
            return node
        }
        try #require(previewNodes.contains { callsBefore.contains($0) },
                     "A preview should also run below the budget in its own unit.")

        try await ledger.append(Self.completedRun("second-charge", on: past.id, cost: Self.usage(
            run: "second-charge", costs: [.usd: 1.25, .aiCredits: 1.25])))
        let after = try await Self.offerWork("after", ledger: ledger, tracker: tracker)
        let boundary = await ledger.allRecords().count
        try await Self.runRound(runner)

        #expect(await agents.calls == callsBefore)
        let records = Array(await ledger.allRecords().dropFirst(boundary))
        #expect(!records.contains {
            if case .runStarted = $0.event.kind { return true }
            if case .previewStarted = $0.event.kind { return true }
            return false
        })
        let reasons = records.compactMap { record -> String? in
            guard case .signalRejected(let ticket, .preview, let reason) = record.event.kind,
                  ticket == after.preview else { return nil }
            return reason
        }
        #expect(reasons.contains(scenario.rejection))
        #expect(await tracker.replies.contains { $0.contains(scenario.rejection) })
    }

    @Test @MainActor
    func policyShowsBudgetUsageAndEachRunNotCoveredByTheBudget() async throws {
        let ledger = try Ledger()
        let model = HarnessViewModel()
        model.policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: nil, defaultBranch: nil)

        let past = GH_172Tests.spec("past")
        try await ledger.append([Self.benchmarkStart(unit: .usd, amount: 19.5), Self.created(past)]
            + Self.completedRun("run-cedar", on: past.id, cost: Self.usage(run: "run-cedar", costs: [.usd: 3.25]))
            + Self.completedRun("run-maple", on: past.id, cost: .agentCreditsRecorded(run: "run-maple", credits: 7.75))
            + [
                LedgerEvent(node: nil, by: .reconciler, kind: .previewStarted(
                    ticket: "preview", node: "unadopted", run: "run-cobalt")),
                LedgerEvent(node: nil, by: .reconciler, kind: .previewFinished(
                    ticket: "preview", run: "run-cobalt", outcome: "posted")),
                LedgerEvent(node: nil, by: .reconciler, kind: Self.usage(
                    run: "run-cobalt", costs: [.aiCredits: 8.5])),
            ])
        model.state = await ledger.workingState()
        await model.refreshHistory(from: ledger)
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1080, height: 1100))
        try #require(RenderedUI.shows("Policy", in: text), "The existing Policy pane must be visible:\n\(text)")

        #expect(RenderedUI.shows("Budget", in: text), "Missing budget section:\n\(text)")
        #expect(RenderedUI.shows("19.5 USD", in: text), "Missing budget amount and unit:\n\(text)")
        #expect(RenderedUI.shows("3.25 USD", in: text) || RenderedUI.shows("3.25 of 19.5 USD", in: text),
                "Only the USD cost should be shown as used:\n\(text)")
        #expect(RenderedUI.shows("not covered", in: text), "Missing the separate not-covered list:\n\(text)")
        Self.expectRun("run-maple", cost: "7.75 AI credits", in: text)
        Self.expectRun("run-cobalt", cost: "8.5 AI credits", in: text)
        let explanations = ["not converted or compared", "not converted and cannot be compared",
                            "not convert or compare", "can't convert or compare", "no conversion or comparison"]
        #expect(explanations.contains { RenderedUI.shows($0, in: text) },
                "Explain that cross-unit amounts aren't converted or compared:\n\(text)")
    }

    enum BudgetCase: CaseIterable, Sendable {
        case usd, aiCredits

        var unit: RunCostUnit { self == .usd ? .usd : .aiCredits }
        var outsideCost: EventKind {
            switch self {
            case .usd: .agentCreditsRecorded(run: "outside-unit", credits: 47.75)
            case .aiCredits: GH_206Tests.usage(run: "outside-unit", costs: [.usd: 47.75])
            }
        }
        var firstCharge: EventKind {
            switch self {
            case .usd: GH_206Tests.usage(run: "first-charge", costs: [.usd: 1.25])
            case .aiCredits: .runCostRecorded(run: "first-charge", aiCredits: 1.25)
            }
        }
        var rejection: String {
            switch self {
            case .usd: "USD budget reached (2.5 of 2.5 USD); no new agent runs will start."
            case .aiCredits: "AI-credit budget reached (2.5 of 2.5 AI credits); no new agent runs will start."
            }
        }
    }

    private static func benchmarkStart(unit: RunCostUnit, amount: Double) -> LedgerEvent {
        let context = BenchmarkSessionContext(startedBy: "Morgan", budget: RunBudget(amount: amount, unit: unit),
                                              pipelineVariant: "relay", harnessBuild: HarnessBuild(commit: nil, modified: false))
        return LedgerEvent(node: nil, by: .human("Morgan"), kind: .benchmarkSessionStarted(context))
    }

    private static func legacyBenchmarkStart(sessionJSON: String) throws -> RecordedEvent {
        // Hash the pre-unit wire payload before the current decoder sees it.
        let payload = """
            {"event":{"at":"2026-01-01T00:00:00Z","by":{"human":{"_0":"Morgan"}},"id":"00000000-0000-0000-0000-000000000206","kind":{"benchmarkSessionStarted":{"_0":\(sessionJSON)}}},"position":0,"previousHash":"\(RecordedEvent.genesisHash)"}
            """
        let hash = Hashing.sha256(payload)
        let record = #"{"hash":"\#(hash)","# + payload.dropFirst()
        return try Hashing.decoder().decode(RecordedEvent.self, from: Data(record.utf8))
    }

    private static func usage(run: RunID, costs: [RunCostUnit: Double]) -> EventKind {
        .runUsageRecorded(run: run, usage: RunUsage(costs: costs))
    }

    private static func created(_ spec: NodeSpec) -> LedgerEvent {
        LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: spec.id))
    }

    private static func completedRun(_ run: RunID, on node: NodeID, cost: EventKind) -> [LedgerEvent] {
        [
            LedgerEvent(node: node, by: .reconciler, kind: .runStarted(run: run, role: .decomposer)),
            LedgerEvent(node: node, by: .reconciler, kind: .runFinished(run: run, outcome: "finished")),
            LedgerEvent(node: node, by: .agent(run: run, role: .decomposer), kind: cost),
        ]
    }

    private static func offerWork(_ stage: String, ledger: Ledger, tracker: GH_172Tests.Tracker) async throws
        -> (scheduled: NodeID, preview: String) {
        let scheduled = GH_172Tests.spec("scheduled-\(stage)", kind: .composite)
        let preview = GH_172Tests.spec("preview-\(stage)", kind: .composite)
        await tracker.add(scheduled)
        await tracker.add(preview)
        try await ledger.append([Self.created(scheduled), LedgerEvent(
            node: scheduled.id, by: .human("Morgan"), kind: .gateOpened(.breakdown))])
        await tracker.send(.preview, to: preview.id, by: .human("Morgan"))
        return (scheduled.id, preview.id)
    }

    private static func runRound(_ runner: Reconciler) async throws {
        let report = try await withHangGuard("Budget test reconciler round") {
            await runner.runRound(waitForAgents: true)
        }
        try #require(report.safeStop == nil, "Unexpected safe stop: \(report.safeStop ?? "")")
    }

    @MainActor
    private static func expectRun(_ run: RunID, cost: String, in text: String) {
        let rows = text.split(whereSeparator: \.isNewline).map(String.init)
        #expect(rows.indices.contains { index in
            RenderedUI.shows(run, in: rows[index])
                && (RenderedUI.shows(cost, in: rows[index])
                    || (index + 1 < rows.count && RenderedUI.shows(cost, in: rows[index + 1])))
        }, "Expected \(run) to be listed with its cost \(cost):\n\(text)")
    }
}
