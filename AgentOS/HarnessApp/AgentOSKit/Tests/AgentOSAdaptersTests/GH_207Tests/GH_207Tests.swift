// Expected API: benchmark set entries and report rows expose budget and budgetUnit;
// BenchmarkReport.Entry accepts budgetUnit when scoring a ledger with runUsageRecorded events.
// EntryResult, Leaf and Totals expose costs keyed by RunCostUnit, and EntryResult exposes
// runsNotCoveredByBudget. BenchmarkReport.write(to:) writes both report formats.
// Reviewer only: criterion 5, the HarnessApp README benchmark documentation.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_207Tests {
    @Test func aNumericSetBudgetMeansAICredits() async throws {
        let result = try await Self.runSet(entries: [("legacy-budget", "4.25")]) { plan in
            let entry = try #require(plan.set.entries.first)
            #expect(entry.budget == 4.25)
            #expect(entry.budgetUnit == .aiCredits)
        }
        #expect(result.status == 0, "\(result.output)")
    }

    @Test func objectSetBudgetsUseTheNamedUnit() async throws {
        let result = try await Self.runSet(entries: [
            ("usd-budget", #"{"amount": 2, "unit": "usd"}"#),
            ("credit-budget", #"{"amount": 7.5, "unit": "aiCredits"}"#)
        ]) { plan in
            let dollars = try #require(plan.set.entries.first { $0.id == "usd-budget" })
            #expect(dollars.budget == 2)
            #expect(dollars.budgetUnit == .usd)
            let credits = try #require(plan.set.entries.first { $0.id == "credit-budget" })
            #expect(credits.budget == 7.5)
            #expect(credits.budgetUnit == .aiCredits)
        }
        #expect(result.status == 0, "\(result.output)")
    }

    @Test func anUnknownSetBudgetUnitRejectsTheSetAndNamesTheEntry() async throws {
        let result = try await Self.runSet(entries: [
            ("valid-entry", "3"),
            ("invalid-budget-entry", #"{"amount": 2, "unit": "credits-per-minute"}"#)
        ]) { _ in
            Issue.record("An invalid set must not start any benchmark entries.")
        }
        #expect(result.status != 0)
        #expect(result.output.contains("invalid-budget-entry"))
        #expect(result.output.contains("credits-per-minute") || result.output.lowercased().contains("unit"),
                "The error must identify the budget unit as the problem: \(result.output)")
    }

    @Test func costsStaySeparateAtEveryReportLevelAndInBothFiles() async throws {
        let first = try await Fixture()
        try await first.preview("breakdown", costs: [.aiCredits: 1, .usd: 0.25])
        try await first.leaf("alpha")
        try await first.run("alpha-copilot", on: "alpha", credits: 4)
        try await first.run("alpha-mixed", on: "alpha", costs: [.aiCredits: 2, .usd: 0.25])
        try await first.run("alpha-usd", on: "alpha", costs: [.usd: 0.5])
        try await first.prove("alpha")
        try await first.leaf("beta")
        try await first.run("beta-mixed", on: "beta", costs: [.aiCredits: 3, .usd: 0.5])
        try await first.prove("beta")

        let repeatRun = try await Fixture()
        try await repeatRun.leaf("repeat")
        try await repeatRun.run("repeat-mixed", on: "repeat", costs: [.aiCredits: 4, .usd: 2.5])
        try await repeatRun.prove("repeat")

        let ui = try await Fixture()
        try await ui.leaf("display")
        try await ui.run("display-mixed", on: "display", costs: [.aiCredits: 2, .usd: 0.75])
        try await ui.prove("display")

        let report = Self.report([
            await first.input(id: "mixed", number: 1),
            await repeatRun.input(id: "mixed", number: 2),
            await ui.input(id: "interface", category: .ui)
        ])
        try Self.expectCosts(in: report)

        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try report.write(to: directory)
        let json = try Data(contentsOf: directory.appending(path: "report.json"))
        try Self.expectCosts(in: JSONDecoder().decode(BenchmarkReport.self, from: json))

        let markdown = try String(contentsOf: directory.appending(path: "report.md"), encoding: .utf8)
        try Self.expectMarkdownCost(16, 4.75, in: Self.section("## Overall", in: markdown))
        try Self.expectMarkdownCost(14, 4, in: Self.section("## small", in: markdown))
        try Self.expectMarkdownCost(2, 0.75, in: Self.section("## ui", in: markdown))
        let firstRun = try Self.section("### mixed: Benchmark mixed (run 1)", in: markdown)
        try Self.expectMarkdownCost(10, 1.5, in: Self.row("mixed", in: firstRun))
        try Self.expectMarkdownCost(6, 0.75, in: Self.row("T-alpha", in: firstRun))
        try Self.expectMarkdownCost(3, 0.5, in: Self.row("T-beta", in: firstRun))
        let secondRun = try Self.section("### mixed: Benchmark mixed (run 2)", in: markdown)
        try Self.expectMarkdownCost(4, 2.5, in: Self.row("mixed", in: secondRun))
    }

    @Test(arguments: [RunCostUnit.aiCredits, .usd])
    func onlyTheBudgetUnitCountsAtProofAndEachRowListsUncoveredRuns(unit: RunCostUnit) async throws {
        let other: RunCostUnit = unit == .usd ? .aiCredits : .usd
        let fixture = try await Fixture()
        try await fixture.leaf("early")
        try await fixture.run("foreign-first", on: "early", costs: [other: 20])
        try await fixture.run("partly-covered", on: "early", costs: [unit: 0.25, other: 2])
        try await fixture.run("charged-first", on: "early", costs: [unit: 1.25])
        try await fixture.prove("early")
        let under = await fixture.input(id: "budgeted", number: 1, budget: 2, unit: unit)

        try await fixture.leaf("at-limit")
        try await fixture.run("foreign-second", on: "at-limit", costs: [other: 10])
        try await fixture.run("charged-to-limit", on: "at-limit", costs: [unit: 0.5])
        try await fixture.prove("at-limit")
        try await fixture.leaf("late")
        try await fixture.run("charged-late", on: "late", costs: [unit: 0.25])
        try await fixture.prove("late")
        let over = await fixture.input(id: "budgeted", number: 2, budget: 2, unit: unit)

        let report = Self.report([under, over])
        let first = try #require(report.entryRuns.first { $0.runNumber == 1 })
        let second = try #require(report.entryRuns.first { $0.runNumber == 2 })
        #expect(first.budget == 2)
        #expect(first.budgetUnit == unit)
        #expect(!first.overBudget, "The other unit must not put this entry over budget.")
        #expect(second.overBudget, "The matching unit alone exceeded the budget.")
        let early = try #require(first.leaves.first { $0.nodeID == "early" })
        #expect(early.proven)
        #expect(early.completedUnattended)
        for (node, completed) in [("early", true), ("at-limit", false), ("late", false)] {
            let leaf = try #require(second.leaves.first { $0.nodeID == node })
            #expect(leaf.proven)
            #expect(leaf.completedUnattended == completed, "Use the matching cost at \(node)'s proof.")
        }
        #expect(Set(first.runsNotCoveredByBudget) == ["foreign-first", "partly-covered"])
        #expect(Set(second.runsNotCoveredByBudget) == ["foreign-first", "partly-covered", "foreign-second"])

        let decoded = try JSONDecoder().decode(BenchmarkReport.self, from: JSONEncoder().encode(report))
        for (number, foreignRuns) in [(1, ["foreign-first", "partly-covered"]),
                                      (2, ["foreign-first", "partly-covered", "foreign-second"])] {
            let decodedRow = try #require(decoded.entryRuns.first { $0.runNumber == number })
            #expect(Set(decodedRow.runsNotCoveredByBudget) == Set(foreignRuns))
            let section = try Self.section("### budgeted: Benchmark budgeted (run \(number))", in: report.markdown)
            let row = try Self.row("budgeted", in: section)
            for run in foreignRuns { #expect(row.contains(run), "Run \(number) must list \(run) in its row.") }
            #expect(!row.contains("charged-"), "Matching-unit-only runs are covered by the budget.")
            if number == 1 { #expect(!row.contains("foreign-second")) }
            #expect(section.lowercased().contains("not covered"))
        }
    }

    @Test func legacyReportNumbersDecodeAsAICreditsAtEveryLevel() throws {
        let report = try JSONDecoder().decode(BenchmarkReport.self, from: Data(Self.legacyReport.utf8))
        let entry = try #require(report.entryRuns.first)
        let leaf = try #require(entry.leaves.first)
        let small = try #require(report.categories.first { $0.category == .small })
        #expect(entry.budget == 20.5)
        #expect(entry.budgetUnit == .aiCredits)
        #expect(entry.costs == [.aiCredits: 12.5])
        #expect(leaf.costs == [.aiCredits: 4.25])
        #expect(small.totals.costs == [.aiCredits: 12.5])
        #expect(report.overall.costs == [.aiCredits: 16])
        #expect(entry.runsNotCoveredByBudget.isEmpty)
    }
}
