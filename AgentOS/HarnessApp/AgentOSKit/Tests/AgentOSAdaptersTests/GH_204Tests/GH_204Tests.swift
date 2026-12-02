// API: AgentRunRecording.record(usage: RunUsage) accumulates costs by RunCostUnit and optional
// input/output tokens; AgentRunRecording.usage is nil until something is reported.
// EventKind.runUsageRecorded(run:usage:) stores the total, and NodeState.recordedCosts
// exposes per-unit totals alongside recordedAICredits.
// Review the diff for AC1's requirement that Core contain no Copilot-specific cost code,
// and for AC6's cost and token documentation in the HarnessApp README and real-repo-mode.md.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_204Tests {
    @Test
    func incrementalReportsAndNestedCopilotFallbackKeepCostsSeparateAndAddTokens() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reviewer = try fixture.copilotReviewer()
        let expected = RunUsage(costs: [.usd: 0.5, .aiCredits: 1.5], inputTokens: 1200, outputTokens: 300)
        let diagnosis = try await fixture.diagnose { recording in
            recording.record(usage: RunUsage(costs: [.usd: 0.125], inputTokens: 1000, outputTokens: 250))
            let result = try await reviewer.review(Self.reviewRequest(in: fixture.directory))
            try #require(result.passed && result.model == "available", "The local CLI fixture must finish via fallback.")
            #expect(recording.aiCredits == 1.5, "Both Copilot attempts must contribute their reported AI credits.")
            recording.record(usage: RunUsage(costs: [.usd: 0.375], inputTokens: 200))
            recording.record(usage: RunUsage(outputTokens: 50))
            #expect(recording.usage == expected, "The enclosing recorder must retain both units and sum each token count.")
        }

        let record = try Self.onlyUsage(in: diagnosis.ledgerRecords, for: diagnosis.run, expected: expected)
        let reopened = try Ledger(store: fixture.store)
        try Self.expectSameUsageEvent(record, in: await reopened.records(for: Self.spec.id),
                                      run: diagnosis.run, expected: expected)
        #expect(await reopened.verifyChain().isIntact, "A multi-unit usage event must remain hash-verifiable on disk.")
    }

    @Test
    func aRunThatReportsNothingHasNeitherUsageNorACostEvent() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let diagnosis = try await fixture.diagnose { recording in
            #expect(recording.usage == nil)
        }

        #expect(Self.costEvents(in: diagnosis.ledgerRecords, for: diagnosis.run).isEmpty)
        let node = try #require(await diagnosis.ledger.workingState().nodes[Self.spec.id])
        #expect(node.recordedCosts.isEmpty, "Not reporting must not create a zero amount in any unit.")
        #expect(node.runsWithoutRecordedCost == 1)
    }

    @Test(arguments: [true, false]) @MainActor
    func usdUsageIsWrittenOnceReopensWithTheSameHashAndShowsOnlyReportedTokens(includeTokens: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let input = includeTokens ? 1200 : nil
        let output = includeTokens ? 300 : nil
        let usage = RunUsage(costs: [.usd: 0.42], inputTokens: input, outputTokens: output)
        let diagnosis = try await fixture.diagnose { $0.record(usage: usage) }
        let record = try Self.onlyUsage(in: diagnosis.ledgerRecords, for: diagnosis.run, expected: usage)

        let reopened = try Ledger(store: fixture.store)
        let records = await reopened.records(for: Self.spec.id)
        try Self.expectSameUsageEvent(record, in: records, run: diagnosis.run, expected: usage)
        #expect(await reopened.verifyChain().isIntact)

        let visibleUsage = includeTokens ? "used 0.42 USD (1200 input tokens, 300 output tokens)" : "used 0.42 USD"
        let restored = try #require(records.first { $0.event.id == record.event.id })
        #expect(restored.event.kind.summary == "\(diagnosis.run) \(visibleUsage)")
        let text = try await Self.ledgerPaneText(reopened)
        #expect(RenderedUI.shows(visibleUsage, in: text), "Rendered ledger pane: \(text)")
    }

    @Test @MainActor
    func aTokensOnlyRunIsRecordedAndShownWithoutInventingACost() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let usage = RunUsage(outputTokens: 300)
        let diagnosis = try await fixture.diagnose { $0.record(usage: usage) }
        let record = try Self.onlyUsage(in: diagnosis.ledgerRecords, for: diagnosis.run, expected: usage)
        let reopened = try Ledger(store: fixture.store)
        let records = await reopened.records(for: Self.spec.id)
        try Self.expectSameUsageEvent(record, in: records, run: diagnosis.run, expected: usage)
        #expect(await reopened.verifyChain().isIntact)
        let node = try #require(await reopened.workingState().nodes[Self.spec.id])
        #expect(node.recordedCosts.isEmpty)
        #expect(node.runsWithoutRecordedCost == 0, "A usage event counts as reported even without a monetary amount.")

        let text = try await Self.ledgerPaneText(reopened)
        #expect(RenderedUI.shows("300 output tokens", in: text), "Rendered ledger pane: \(text)")
        let restored = try #require(records.first { $0.event.id == record.event.id })
        let summary = restored.event.kind.summary
        #expect(summary.contains(diagnosis.run))
        #expect(!summary.contains("input tokens"))
        #expect(!summary.contains("USD"))
        #expect(!summary.contains("AI credits"))
    }

    @Test
    func usdUsageFromAnUnadoptedPreviewIsRecordedWithoutABudget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let usage = RunUsage(costs: [.usd: 0.42], inputTokens: 1200)
        let ledger = try Ledger(store: fixture.store)
        let tracker = LocalTracker(store: nil)
        let human = Participant.human("Test operator")
        let ticket = await tracker.createTicket(title: "Add a greeting", description: "Greet the user",
                                                acceptanceCriteria: ["The greeting is visible"], by: human)
        await tracker.addLabel(HarnessCommand.preview.label, to: ticket.key, by: human)
        let reconciler = fixture.reconciler(ledger: ledger, tracker: tracker) { $0.record(usage: usage) }
        try await Self.finishRound(reconciler)

        let records = await ledger.allRecords()
        let run = try #require(records.lazy.compactMap { record -> RunID? in
            guard case .previewFinished(let key, let run, let outcome) = record.event.kind,
                  key == ticket.key, outcome.hasSuffix("posted") else { return nil }
            return run
        }.first, "The reconciler must finish a preview for the unadopted ticket.")
        let cost = try Self.onlyUsage(in: records, for: run, expected: usage)
        #expect(cost.event.node == nil, "A preview has a run, not an adopted node.")
    }

    @Test @MainActor
    func bothPreChangeCostEventsReplayWithTheirOriginalHashesAndShowAICredits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originalHashes = try Self.writeLegacyHistory(to: fixture.store.fileURL)
        let ledger = try Ledger(store: fixture.store)
        let chain = await ledger.verifyChain()
        #expect(chain.isIntact)
        #expect(chain.checked == originalHashes.count)
        let records = await ledger.allRecords()
        #expect(records.map(\.hash) == originalHashes)

        let creditSummaries = ["old-author used 1.5 AI credits", "old-review used 1.5 AI credits"]
        for summary in creditSummaries {
            #expect(records.contains { $0.event.kind.summary == summary })
        }
        let text = try await Self.ledgerPaneText(ledger)
        for summary in creditSummaries {
            #expect(RenderedUI.shows(summary, in: text), "Rendered legacy ledger pane: \(text)")
        }

        let node = try #require(await ledger.workingState().nodes[Self.spec.id])
        #expect(node.recordedAICredits == 3)
        #expect(node.recordedCosts == [.aiCredits: 3], "Both legacy event forms must contribute to the AI-credit unit.")
        #expect(node.runsWithoutRecordedCost == 0)
    }

    @Test
    func aNodesAICreditAndUSDTotalsStaySeparateAcrossRuns() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let diagnosis = try await fixture.diagnose(previousCredits: 1.5) {
            $0.record(usage: RunUsage(costs: [.usd: 0.42]))
        }

        let reopened = try Ledger(store: fixture.store)
        let node = try #require(await reopened.workingState().nodes[Self.spec.id])
        #expect(node.recordedAICredits == 1.5)
        #expect(node.recordedCosts == [.aiCredits: 1.5, .usd: 0.42], "A node must not total unlike units into 1.92.")
        #expect(node.runsWithoutRecordedCost == 0, "The USD run \(diagnosis.run) is a run with reported cost.")
    }
}

private extension GH_204Tests {
    static func costEvents(in records: [RecordedEvent], for run: RunID) -> [RecordedEvent] {
        records.filter { record in
            switch record.event.kind {
            case .runUsageRecorded(let id, _), .agentCreditsRecorded(let id, _), .runCostRecorded(let id, _):
                return id == run
            default:
                return false
            }
        }
    }

    static func onlyUsage(in records: [RecordedEvent], for run: RunID, expected: RunUsage) throws -> RecordedEvent {
        let costs = Self.costEvents(in: records, for: run)
        try #require(costs.count == 1, "Run \(run) must write exactly one cost/usage event, not \(costs.count).")
        let record = try #require(costs.first)
        guard case .runUsageRecorded(let recordedRun, let usage) = record.event.kind else {
            throw AgentFailure("Run \(run) did not write a unit-aware usage event: \(record.event.kind.summary)")
        }
        #expect(recordedRun == run)
        #expect(usage == expected)
        return record
    }

    static func expectSameUsageEvent(_ original: RecordedEvent, in records: [RecordedEvent],
                                     run: RunID, expected: RunUsage) throws {
        let loaded = try Self.onlyUsage(in: records, for: run, expected: expected)
        #expect(loaded.event.id == original.event.id)
        #expect(loaded.event.node == original.event.node)
        #expect(loaded.hash == original.hash)
    }

    @MainActor static func ledgerPaneText(_ ledger: Ledger) async throws -> String {
        let model = HarnessViewModel()
        await model.refreshLedger(from: ledger)
        return try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1100, height: 650))
    }
}
