// Expected API: EventKind.runUsageRecorded(run:usage:) records RunUsage costs
// keyed by RunCostUnit.aiCredits or .usd. Reconciler posts the cost summary to
// the tracker at parent proof, and ProcessPane shows it for the selected node
// via HarnessViewModel's ledger snapshot. No new UI API is required.
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite
struct GH_205Tests {
    private typealias Fixture = GH_87Tests.Fixture

    @Test(arguments: [0, 1, 2])
    func provenParentReportsSeparateUnitTotalsForEveryRow(missingRuns: Int) async throws {
        let fixture = try Fixture()
        try await fixture.seed()
        try await Self.recordMixedCosts(in: fixture)
        try await Self.recordMissingRuns(missingRuns, in: fixture)
        let rows = try await Self.provenParentCostRows(in: fixture)

        let marker = Self.missingMarker(missingRuns)
        try Self.expectLeaf(Fixture.firstLeafTicket, in: rows,
                            amounts: ["1.5 AI credits", "0.42 USD"], marker: marker)
        try Self.expectLeaf(Fixture.secondLeafTicket, in: rows, amounts: ["0.3 USD"])
        Self.expectRow(in: rows, prefix: "**Breakdown:** ", amounts: ["0.5 AI credits", "0.23 USD"])
        let totalLabel = missingRuns == 0 ? "**Total:** " : "**Total:** at least "
        Self.expectRow(in: rows, prefix: totalLabel, amounts: ["2 AI credits", "0.95 USD"])
    }

    @Test(arguments: [0, 1, 2])
    func creditOnlyCommentKeepsItsAmountsAndMarksAnIncompleteTotal(missingRuns: Int) async throws {
        let fixture = try Fixture()
        try await fixture.seed()
        try await fixture.run(on: Fixture.parentID, id: "credit-breakdown", role: .decomposer, credits: 0.5)
        try await fixture.run(on: Fixture.firstLeafID, id: "credit-first", role: .implementer, credits: 1.5)
        try await fixture.run(on: Fixture.secondLeafID, id: "credit-second", role: .implementer, credits: 1)
        try await Self.recordMissingRuns(missingRuns, in: fixture)
        let rows = try await Self.provenParentCostRows(in: fixture)

        try Self.expectLeaf(Fixture.firstLeafTicket, in: rows,
                            amounts: ["1.5 AI credits"], marker: Self.missingMarker(missingRuns))
        try Self.expectLeaf(Fixture.secondLeafTicket, in: rows, amounts: ["1 AI credits"])
        Self.expectRow(in: rows, prefix: "**Breakdown:** ", amounts: ["0.5 AI credits"])
        let totalLabel = missingRuns == 0 ? "**Total:** " : "**Total:** at least "
        Self.expectRow(in: rows, prefix: totalLabel, amounts: ["3 AI credits"])
    }

    @Test(arguments: [0, 2])
    @MainActor
    func processDetailsShowTheSelectedNodesCostPerUnitAndMissingRunCount(missingRuns: Int) async throws {
        let fixture = try Fixture()
        try await fixture.seed()
        try await Self.recordMixedCosts(in: fixture)
        try await Self.recordMissingRuns(missingRuns, in: fixture)

        let model = HarnessViewModel()
        model.state = await fixture.ledger.workingState()
        await model.refreshHistory(from: fixture.ledger)
        model.selectedNodeID = Fixture.firstLeafID
        let text = try RenderedUI.text(
            of: ProcessPane().environment(model).environment(\.locale, Locale(identifier: "en_US")),
            size: CGSize(width: 1_500, height: 1_200)
        )
        try #require(RenderedUI.shows(Fixture.firstLeafTitle, in: text),
                     "The rendered Process pane must include the selected node's details: \(text)")

        let labels = Self.amountLists(["1.5 AI credits", "0.42 USD"]).map {
            "Cost: \($0)\(Self.missingMarker(missingRuns))"
        }
        #expect(labels.contains { RenderedUI.shows($0, in: text) },
                "Expected one of \(labels) in the selected node's rendered details:\n\(text)")
        if missingRuns == 0 {
            #expect(!RenderedUI.shows("without a reported cost", in: text),
                    "Complete node costs must not be marked incomplete.")
        }
    }

    private static func recordMixedCosts(in fixture: Fixture) async throws {
        try await fixture.run(on: Fixture.parentID, id: "credit-breakdown", role: .decomposer, credits: 0.5)
        try await fixture.run(on: Fixture.firstLeafID, id: "credit-first", role: .testAuthor, credits: 0.5)
        try await Self.recordUsage(in: fixture, on: Fixture.firstLeafID, run: "mixed-first-build",
                                   role: .implementer, costs: [.aiCredits: 1, .usd: 0.17])
        try await Self.recordUsage(in: fixture, on: Fixture.firstLeafID, run: "usd-first-retry",
                                   role: .implementer, costs: [.usd: 0.25])
        try await Self.recordUsage(in: fixture, on: Fixture.secondLeafID, run: "usd-second",
                                   role: .implementer, costs: [.usd: 0.3])
        try await Self.recordUsage(in: fixture, on: Fixture.parentID, run: "usd-breakdown",
                                   role: .decomposer, costs: [.usd: 0.1])
        try await Self.recordUsage(in: fixture, on: Fixture.parentID, run: "usd-breakdown-retry",
                                   role: .decomposer, costs: [.usd: 0.13])
    }

    private static func recordUsage(
        in fixture: Fixture, on node: NodeID, run: RunID, role: AgentRole, costs: [RunCostUnit: Double]
    ) async throws {
        try await fixture.ledger.append([
            LedgerEvent(node: node, by: .reconciler, kind: .runStarted(run: run, role: role)),
            LedgerEvent(node: node, by: .agent(run: run, role: role),
                        kind: .runUsageRecorded(run: run, usage: RunUsage(costs: costs))),
            LedgerEvent(node: node, by: .agent(run: run, role: role),
                        kind: .runFinished(run: run, outcome: "completed")),
        ])
    }

    private static func recordMissingRuns(_ count: Int, in fixture: Fixture) async throws {
        for index in 0..<count {
            try await fixture.run(on: Fixture.firstLeafID, id: "unreported-\(index)",
                                  role: .implementer, credits: nil, outcome: "failed")
        }
    }

    private static func provenParentCostRows(in fixture: Fixture) async throws -> [String] {
        try await withHangGuard("Parent proof and cost comment") {
            try await fixture.proveParent()
            return try await fixture.costComment().components(separatedBy: .newlines)
        }
    }

    private static func missingMarker(_ count: Int) -> String {
        guard count > 0 else { return "" }
        let noun = count == 1 ? "run" : "runs"
        return " (\(count) \(noun) without a reported cost)"
    }

    private static func amountLists(_ amounts: [String]) -> [String] {
        let forward = amounts.joined(separator: ", ")
        return amounts.count == 1 ? [forward] : [forward, amounts.reversed().joined(separator: ", ")]
    }

    private static func expectLeaf(
        _ ticket: String, in rows: [String], amounts: [String], marker: String = "",
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) throws {
        let row = try #require(rows.first { $0.contains(ticket) }, "No cost row for \(ticket): \(rows)",
                               sourceLocation: sourceLocation)
        let suffixes = Self.amountLists(amounts).map { ": \($0)\(marker)" }
        #expect(suffixes.contains { row.hasSuffix($0) },
                "Expected one of \(suffixes) at the end of \(row)", sourceLocation: sourceLocation)
    }

    private static func expectRow(
        in rows: [String], prefix: String, amounts: [String],
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) {
        let expected = Self.amountLists(amounts).map { prefix + $0 }
        #expect(expected.contains { rows.contains($0) },
                "Expected one of \(expected) in \(rows)", sourceLocation: sourceLocation)
    }
}
