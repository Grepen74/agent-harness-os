// API: AgentRunRecording.current records RunUsage through the Reconciler; the
// ledger exposes it through EventKind.runUsageRecorded, recordedRunCosts and
// per-node recordedCosts.
// The Process pane and proven ticket show those costs by unit. A benchmark
// Reconciler, PolicyPane and BenchmarkReport consume the same ledger history.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_208Tests {
    @Test @MainActor
    func mixedRuntimeRunsKeepLedgerTokensAndProvenRequirementCostsSeparate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ticket = await fixture.start()
        try await fixture.drain()
        await fixture.signal(.build, on: ticket)
        try await fixture.drain()

        let state = await fixture.ledger.workingState()
        let parent = try #require(state.node(forTicket: ticket))
        try #require(parent.phase == .proven, "The reconciler must prove the parent before posting its costs.")
        let leaves = state.requirementLeaves(for: parent.id)
        try #require(leaves.count == 2 && leaves.allSatisfy { $0.phase == .proven })

        let records = await fixture.ledger.allRecords()
        try Self.expectUsage(.init(costs: [.usd: 0.42], inputTokens: 1200, outputTokens: 300),
                             for: .decomposer, on: parent.id, in: records)
        for leaf in leaves {
            try Self.expectUsage(.init(costs: [.usd: 0.42], inputTokens: 800, outputTokens: 200),
                                 for: .testAuthor, on: leaf.id, in: records)
            try Self.expectUsage(.init(costs: [.aiCredits: 0.25]), for: .implementer, on: leaf.id, in: records)
            #expect(leaf.recordedCosts == [.aiCredits: 0.25, .usd: 0.42])
        }

        let comments = await fixture.tracker.ticket(ticket)?.comments ?? []
        let comment = try #require(comments.first { $0.text.contains("**Total:**") },
                                   "The proven parent's ticket must receive its cost comment.")
        let rows = comment.text.components(separatedBy: .newlines)
        let total = try #require(rows.first { $0.hasPrefix("**Total:** ") })
        #expect(Self.amounts(String(total.dropFirst("**Total:** ".count))) == ["0.5 AI credits", "1.26 USD"])
        for leaf in leaves {
            let row = try #require(rows.first { $0.contains(leaf.ticket) }, "Missing \(leaf.ticket) in:\n\(comment.text)")
            let cost = try #require(row.range(of: ": ", options: .backwards))
            #expect(Self.amounts(String(row[cost.upperBound...])) == ["0.25 AI credits", "0.42 USD"])
        }

        let leaf = try #require(leaves.first)
        let model = HarnessViewModel()
        model.state = state
        model.selectedNodeID = leaf.id
        await model.refreshHistory(from: fixture.ledger)
        let text = try RenderedUI.text(of: ProcessPane().environment(model), size: CGSize(width: 1500, height: 1200))
        try #require(RenderedUI.shows(leaf.spec.title, in: text), "Selected node not visible:\n\(text)")
        #expect(RenderedUI.shows("Cost: 0.25 AI credits, 0.42 USD", in: text)
                || RenderedUI.shows("Cost: 0.42 USD, 0.25 AI credits", in: text), "Node costs:\n\(text)")
    }

    @Test @MainActor
    func benchmarkStopsAtTheCreditLimitAndListsUSDRunCostsOutsideTheBudget() async throws {
        let budget = RunBudget(amount: 0.25, unit: .aiCredits)
        let fixture = try Fixture(budget: budget)
        defer { fixture.cleanUp() }
        try await fixture.recordBenchmarkStart(budget)
        let ticket = await fixture.start()
        try await fixture.drain()

        let before = await fixture.ledger.workingState()
        let parent = try #require(before.node(forTicket: ticket))
        let ready = before.requirementLeaves(for: parent.id)
        try #require(ready.count == 2 && ready.allSatisfy { $0.phase == .ready },
                     "Both builds must be ready before opening the benchmark build gate.")
        #expect(before.totalRecordedCosts[.usd, default: 0] > budget.amount)
        #expect(before.totalRecordedCosts[.aiCredits, default: 0] == 0)
        #expect(!(await fixture.runner.benchmarkBudgetReached()))
        let gate = try #require(await fixture.runner.nextBenchmarkGate(), "USD spend must not block the build gate.")
        try #require(gate.ticket == ticket && gate.command == .build)
        await fixture.signal(gate.command, on: gate.ticket)
        try await fixture.drain()

        let records = await fixture.ledger.allRecords()
        let builds = Self.starts(of: .implementer, in: records)
        let build = try #require(builds.first, "The first build must start despite the USD spend.")
        #expect(builds.count == 1, "The other ready build must not start after the first spends the credit budget.")
        #expect(ready.contains { $0.id == build.node })
        let charge = try #require(records.firstIndex {
            guard let cost = $0.event.kind.recordedRunCosts else { return false }
            return cost.run == build.run && cost.costs == [.aiCredits: 0.25]
        })
        #expect(await fixture.runner.benchmarkBudgetReached())
        #expect(!records.dropFirst(charge + 1).contains {
            if case .runStarted = $0.event.kind { return true }
            return false
        })

        let usdRuns = Set((Self.starts(of: .decomposer, in: records) + Self.starts(of: .testAuthor, in: records)).map(\.run))
        try #require(usdRuns.count == 3)
        let entry = BenchmarkReport.Entry(id: "mixed-runtime", title: parent.spec.title, category: .small,
                                          budget: budget.amount, budgetUnit: budget.unit)
        let input = BenchmarkReport.EntryRun(entry: entry, runNumber: 1, baseline: .passed, ledger: records, wallTime: 0)
        let report = BenchmarkReport.build(from: [input], allowModified: false, harnessBuild: Fixture.build)
        let result = try #require(report.entryRuns.first)
        #expect(result.overBudget)
        #expect(result.costs[.aiCredits] == 0.25)
        let usdTotal = try #require(result.costs[.usd])
        #expect(abs(usdTotal - 1.26) < 0.000_001)
        #expect(Set(result.runsNotCoveredByBudget) == usdRuns)

        let table = report.markdown.components(separatedBy: .newlines)
        let header = try #require(table.first { $0.hasPrefix("| Entry |") })
        let row = try #require(table.first { $0.hasPrefix("| mixed-runtime |") })
        let cells = Array(zip(
            header.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) },
            row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        ))
        #expect(Self.amounts(cells.first { $0.0 == "Cost" }?.1 ?? "") == ["0.25 AI credits", "1.26 USD"])
        #expect(Self.amounts(cells.first { $0.0 == "Runs not covered by budget" }?.1 ?? "") == usdRuns)

        let model = HarnessViewModel()
        model.state = await fixture.ledger.workingState()
        await model.refreshHistory(from: fixture.ledger)
        let text = try RenderedUI.text(of: PolicyPane().environment(model), size: CGSize(width: 1080, height: 720))
        #expect(RenderedUI.shows("Used 0.25 AI credits of 0.25 AI credits", in: text), "Policy budget:\n\(text)")
        #expect(RenderedUI.shows("not covered by the budget", in: text), "Policy uncovered-cost section:\n\(text)")
        for run in usdRuns {
            #expect(RenderedUI.shows("\(run): 0.42 USD", in: text), "Missing uncovered run \(run):\n\(text)")
        }
        #expect(!RenderedUI.shows(build.run, in: text), "The credit run is covered by the budget:\n\(text)")
    }

    private static func starts(of role: AgentRole, in records: [RecordedEvent]) -> [(node: NodeID?, run: RunID)] {
        records.compactMap { record in
            guard case .runStarted(let run, let startedRole) = record.event.kind,
                  startedRole == role else { return nil }
            return (record.event.node, run)
        }
    }

    private static func expectUsage(
        _ expected: RunUsage, for role: AgentRole, on node: NodeID, in records: [RecordedEvent],
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) throws {
        let start = try #require(Self.starts(of: role, in: records).first { $0.node == node },
                                 "Missing \(role) start for \(node)", sourceLocation: sourceLocation)
        let usages = records.compactMap { record -> RunUsage? in
            guard record.event.node == node else { return nil }
            let kind = record.event.kind
            if case .runUsageRecorded(let run, let usage) = kind, run == start.run { return usage }
            guard let cost = kind.recordedRunCosts, cost.run == start.run else { return nil }
            return RunUsage(costs: cost.costs)
        }
        #expect(usages == [expected], "Usage for \(start.run) on \(node)", sourceLocation: sourceLocation)
    }

    private static func amounts(_ text: String) -> Set<String> {
        Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }
}
