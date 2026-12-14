// Expected API: AgentOSAdapters.BenchmarkComparison.markdown(baseline:candidate:)
// renders the Markdown comparison for two already-paired BenchmarkReports.
// Reviewer only: criterion 6, the HarnessApp README and Help benchmark documentation.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_223Tests {
    @Test func categoryAndOverallTotalsSumEveryRunAndShowBothSides() async throws {
        let markdown = try await Self.compare(
            baseline: [
                .small: [
                    Sample(1, [.aiCredits: 11], failedLandings: 1),
                    Sample(1, [.aiCredits: 7.25], extraAgentRuns: 1, failedLandings: 1)
                ],
                .ui: [
                    Sample(1, [.usd: 2.5], extraAgentRuns: 2, failedLandings: 1),
                    Sample(1, [.usd: 1], failedLandings: 1)
                ]
            ],
            candidate: [
                .small: [
                    Sample(2, [.aiCredits: 3], extraAgentRuns: 2),
                    Sample(2, [.aiCredits: 5.5], failedLandings: 1)
                ],
                .ui: [
                    Sample(0, [.usd: 1.25], extraAgentRuns: 1, failedLandings: 2),
                    Sample(1, [.usd: 3], extraAgentRuns: 1)
                ]
            ])

        try Self.expectTotals("small", in: markdown,
                              baseline: Totals(2, [.aiCredits: 18.25], 7, 4),
                              candidate: Totals(4, [.aiCredits: 8.5], 8, 5), difference: 2)
        try Self.expectTotals("ui", in: markdown,
                              baseline: Totals(2, [.usd: 3.5], 8, 4),
                              candidate: Totals(1, [.usd: 4.25], 8, 3), difference: -1)
        try Self.expectTotals("Overall", in: markdown,
                              baseline: Totals(4, [.aiCredits: 18.25, .usd: 3.5], 15, 8),
                              candidate: Totals(5, [.aiCredits: 8.5, .usd: 4.25], 16, 8), difference: 1)
    }

    @Test func moreCompletionsWithNoCategoryRegressionAreBetterEvenAtHigherCost() async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(1, [.aiCredits: 12])], .ui: [Sample(1, [.aiCredits: 4])]],
            candidate: [.small: [Sample(2, [.aiCredits: 20])], .ui: [Sample(1, [.aiCredits: 4])]])
        try Self.expectVerdict("better", in: markdown)
    }

    @Test(arguments: [RunCostUnit.aiCredits, .usd], [40.0, 39.0])
    func equalCategoryCountsAndAtLeastTenPercentLowerOverallCostAreBetter(unit: RunCostUnit, uiCost: Double) async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(1, [unit: 70])], .ui: [Sample(2, [unit: 30])]],
            candidate: [.small: [Sample(1, [unit: 50])], .ui: [Sample(2, [unit: uiCost])]])
        try Self.expectVerdict("better", in: markdown)
        #expect(!Self.hasCostClauseUnavailableNote(in: markdown), "Costs in the same unit can be compared.")
    }

    @Test(arguments: [90.01, 100, 110])
    func equalCategoryCountsWithoutEnoughSavingsAreNotShownToBeBetter(cost: Double) async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(2, [.aiCredits: 100])]],
            candidate: [.small: [Sample(2, [.aiCredits: cost])]])
        try Self.expectVerdict("not shown to be better", in: markdown)
        #expect(!Self.hasCostClauseUnavailableNote(in: markdown), "Costs in the same unit can be compared.")
    }

    @Test func equalCountsAndTwoZeroCostsAreNotShownToBeBetter() async throws {
        let samples: [BenchmarkReport.Category: [Sample]] = [.small: [Sample(1, [.aiCredits: 0])]]
        let markdown = try await Self.compare(baseline: samples, candidate: samples)
        try Self.expectVerdict("not shown to be better", in: markdown)
    }

    @Test(arguments: IncompatibleCosts.allCases)
    func incompatibleCostsStaySeparateAndCannotWinOnCostAlone(example: IncompatibleCosts) async throws {
        let (baseline, candidate) = example.costs
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(1, baseline)]],
            candidate: [.small: [Sample(1, candidate)]])

        try Self.expectVerdict("not shown to be better", in: markdown)
        Self.expectCostClauseUnavailable(in: markdown)
        for section in ["small", "Overall"] {
            let table = try Self.table(in: markdown, section: section)
            Self.expectCost(baseline, shown: try table.cell(row: "Baseline", column: "Cost"))
            Self.expectCost(candidate, shown: try table.cell(row: "Candidate", column: "Cost"))
        }
    }

    @Test func differentCostUnitsDoNotPreventAWinOnCompletions() async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(1, [.aiCredits: 10])]],
            candidate: [.small: [Sample(2, [.usd: 40])]])
        try Self.expectVerdict("better", in: markdown)
        Self.expectCostClauseUnavailable(in: markdown)
    }

    @Test func differentUnitsAcrossOtherwiseComparableCategoriesDoNotQualifyForTheCostRule() async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(1, [.aiCredits: 100])], .ui: [Sample(1, [.usd: 10])]],
            candidate: [.small: [Sample(1, [.aiCredits: 10])], .ui: [Sample(1, [.usd: 1])]])
        try Self.expectVerdict("not shown to be better", in: markdown)
        Self.expectCostClauseUnavailable(in: markdown)
    }

    @Test func fewerOverallCompletionsAreWorseEvenWhenCheaperAndOneCategoryImproves() async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(2, [.usd: 70])], .ui: [Sample(1, [.usd: 30])]],
            candidate: [.small: [Sample(0, [.usd: 1])], .ui: [Sample(2, [.usd: 1])]])
        try Self.expectVerdict("worse", in: markdown)
    }

    @Test(arguments: [1, 2])
    func aCategoryRegressionPreventsBetterDespiteEqualOrHigherOverallCompletions(gains: Int) async throws {
        let markdown = try await Self.compare(
            baseline: [.small: [Sample(0, [.aiCredits: 50])], .ui: [Sample(2, [.aiCredits: 50])]],
            candidate: [.small: [Sample(gains, [.aiCredits: 1])], .ui: [Sample(1, [.aiCredits: 1])]])
        try Self.expectVerdict("not shown to be better", in: markdown)
    }

    enum IncompatibleCosts: CaseIterable, Sendable {
        case differentSingleUnits, onlyBaselineMixed, onlyCandidateMixed, bothMixedWithIdenticalUnitSets

        var costs: ([RunCostUnit: Double], [RunCostUnit: Double]) {
            switch self {
            case .differentSingleUnits: ([.aiCredits: 100], [.usd: 1.25])
            case .onlyBaselineMixed: ([.aiCredits: 100, .usd: 10], [.aiCredits: 9])
            case .onlyCandidateMixed: ([.aiCredits: 100], [.aiCredits: 9, .usd: 1.25])
            case .bothMixedWithIdenticalUnitSets: ([.aiCredits: 100, .usd: 10], [.aiCredits: 9, .usd: 1.25])
            }
        }
    }

    private struct Sample {
        let completed: Int
        let costs: [RunCostUnit: Double]
        let extraAgentRuns: Int
        let failedLandings: Int

        init(_ completed: Int, _ costs: [RunCostUnit: Double], extraAgentRuns: Int = 0, failedLandings: Int = 0) {
            self.completed = completed
            self.costs = costs
            self.extraAgentRuns = extraAgentRuns
            self.failedLandings = failedLandings
        }

        func entryRun(category: BenchmarkReport.Category, number: Int) async throws -> BenchmarkReport.EntryRun {
            let entryID = "benchmark-\(category.rawValue)"
            let entry = BenchmarkReport.Entry(id: entryID, title: "Work in \(category.rawValue)",
                                              category: category, budget: 1_000)
            let root = "\(entryID)-\(number)"
            let leaves = ["\(root)-a", "\(root)-b"]
            var events: [LedgerEvent] = []
            func add(_ node: NodeID?, _ kinds: EventKind...) {
                events += kinds.map { LedgerEvent(node: node, by: .reconciler, kind: $0,
                                                  at: Date(timeIntervalSince1970: 1_000)) }
            }
            func create(_ id: NodeID, parent: NodeID? = nil) {
                let spec = NodeSpec(id: id, parent: parent, kind: parent == nil ? .composite : .leaf,
                                    title: "Work \(id)", intent: "Replay benchmark work",
                                    acceptanceCriteria: ["Work is proven"])
                add(id, .nodeCreated(spec: spec, ticket: id))
            }
            func agent(_ id: NodeID, run: RunID, role: AgentRole, cost: [RunCostUnit: Double] = [:]) {
                add(id, .runStarted(run: run, role: role))
                if !cost.isEmpty { add(id, .runUsageRecorded(run: run, usage: RunUsage(costs: cost))) }
                add(id, .runFinished(run: run, outcome: "finished"))
            }
            func check(_ ids: [NodeID], run: RunID, passed: Bool) {
                add(nil, .landingBatchChecked(LandingBatchCheck(
                    name: "Landing batch", branch: "agentos/\(root)", nodes: ids,
                    candidateCommit: "commit-\(run)", passed: passed, run: run)))
            }

            create(root)
            agent(root, run: "\(root)-breakdown", role: .decomposer, cost: costs)
            add(root, .phaseChanged(to: .split))
            for leaf in leaves {
                create(leaf, parent: root)
                agent(leaf, run: "\(leaf)-build", role: .implementer)
            }
            for index in 0..<extraAgentRuns {
                agent(leaves[0], run: "\(root)-extra-\(index)", role: .implementer)
            }
            for index in 0..<failedLandings {
                check([leaves[1]], run: "\(root)-rejected-\(index)", passed: false)
            }
            let proven = Array(leaves.prefix(completed))
            if !proven.isEmpty {
                check(proven, run: "\(root)-landing", passed: true)
                for leaf in proven { add(leaf, .landed(commit: "landed-\(leaf)"), .phaseChanged(to: .proven)) }
            }
            let ledger = try Ledger()
            let records = try await ledger.append(events)
            return BenchmarkReport.EntryRun(entry: entry, runNumber: number, baseline: .passed,
                                            ledger: records, wallTime: 0)
        }
    }

    private static func report(_ samples: [BenchmarkReport.Category: [Sample]]) async throws -> BenchmarkReport {
        var entries: [BenchmarkReport.EntryRun] = []
        for category in BenchmarkReport.Category.allCases {
            for (index, sample) in samples[category, default: []].enumerated() {
                entries.append(try await sample.entryRun(category: category, number: index + 1))
            }
        }
        return BenchmarkReport.build(from: entries, allowModified: false,
                                     harnessBuild: HarnessBuild(commit: "abcdef0123456789", modified: false))
    }

    private static func compare(baseline: [BenchmarkReport.Category: [Sample]],
                                candidate: [BenchmarkReport.Category: [Sample]]) async throws -> String {
        let baseline = try await Self.report(baseline)
        let candidate = try await Self.report(candidate)
        return BenchmarkComparison.markdown(baseline: baseline, candidate: candidate)
    }

    private static func expectVerdict(_ verdict: String, in markdown: String,
                                      sourceLocation: Testing.SourceLocation = #_sourceLocation) throws {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let heading = try #require(lines.firstIndex { $0.hasPrefix("# ") },
                                   "Missing comparison heading", sourceLocation: sourceLocation)
        let verdictLine = lines.dropFirst(heading + 1).first
        #expect(verdictLine == "Verdict: \(verdict)", "The line immediately after the heading is the verdict.",
                sourceLocation: sourceLocation)
    }

    private static func expectCostClauseUnavailable(in markdown: String,
                                                    sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        #expect(Self.hasCostClauseUnavailableNote(in: markdown),
                "Explain that the cost clause does not apply because the cost units differ.", sourceLocation: sourceLocation)
    }

    private static func hasCostClauseUnavailableNote(in markdown: String) -> Bool {
        markdown.lowercased().components(separatedBy: "\n\n").contains { paragraph in
            let reason = ["differ", "mixed", "incompatib"].contains { paragraph.contains($0) }
            let unavailable = ["not appl", "n't appl", "cannot compar", "can't compar", "not comparable",
                               "skip", "disable"].contains { paragraph.contains($0) }
            return paragraph.contains("cost") && paragraph.contains("unit") && reason && unavailable
        }
    }

    private struct Totals {
        let completed: Int
        let costs: [RunCostUnit: Double]
        let agentRuns: Int
        let landingAttempts: Int

        init(_ completed: Int, _ costs: [RunCostUnit: Double], _ agentRuns: Int, _ landingAttempts: Int) {
            self.completed = completed
            self.costs = costs
            self.agentRuns = agentRuns
            self.landingAttempts = landingAttempts
        }
    }

    private static func expectTotals(_ section: String, in markdown: String, baseline: Totals, candidate: Totals,
                                     difference: Int, sourceLocation: Testing.SourceLocation = #_sourceLocation) throws {
        let table = try Self.table(in: markdown, section: section, sourceLocation: sourceLocation)
        for (side, totals) in [("Baseline", baseline), ("Candidate", candidate)] {
            for (column, expected) in [("Completed unattended", totals.completed), ("Agent runs", totals.agentRuns),
                                       ("Landing attempts", totals.landingAttempts)] {
                let shown = try table.cell(row: side, column: column, sourceLocation: sourceLocation)
                #expect(Int(shown) == expected, "\(section): \(side) \(column)", sourceLocation: sourceLocation)
            }
            let shownCost = try table.cell(row: side, column: "Cost", sourceLocation: sourceLocation)
            Self.expectCost(totals.costs, shown: shownCost, sourceLocation: sourceLocation)
        }
        let shownDifference = try table.cell(row: "Difference", column: "Completed unattended",
                                             sourceLocation: sourceLocation)
        #expect(Int(shownDifference) == difference, "\(section): candidate minus baseline",
                sourceLocation: sourceLocation)
    }

    private static func expectCost(_ costs: [RunCostUnit: Double], shown: String,
                                   sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        let amounts = shown.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(amounts.count == costs.count, "Show one amount per unit, without conversion: \(shown)",
                sourceLocation: sourceLocation)
        for (unit, amount) in costs {
            let label = unit == .aiCredits ? " AI credits" : " USD"
            #expect(amounts.contains { $0.hasSuffix(label) && Double($0.dropLast(label.count)) == amount },
                    "Expected \(amount)\(label) in \(shown)", sourceLocation: sourceLocation)
        }
    }

    private struct Table {
        let section: String
        let rows: [[String]]

        func cell(row: String, column: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) throws -> String {
            let headers = try #require(rows.first { $0.contains(column) }, "\(section): missing \(column) column",
                                       sourceLocation: sourceLocation)
            let index = try #require(headers.firstIndex(of: column), sourceLocation: sourceLocation)
            let cells = try #require(rows.first { $0.first?.lowercased() == row.lowercased() },
                                     "\(section): missing \(row) row", sourceLocation: sourceLocation)
            return try #require(cells.dropFirst(index).first, "\(section): missing \(row) \(column) value",
                                sourceLocation: sourceLocation)
        }
    }

    private static func table(in markdown: String, section: String,
                              sourceLocation: Testing.SourceLocation = #_sourceLocation) throws -> Table {
        let lines = markdown.split(whereSeparator: \.isNewline)
        let start = try #require(lines.firstIndex { $0.lowercased() == "## \(section.lowercased())" },
                                 "Missing \(section) comparison totals", sourceLocation: sourceLocation)
        let rows = lines.dropFirst(start + 1).prefix { !$0.hasPrefix("#") }.filter { $0.hasPrefix("|") }.map { line in
            line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast(line.hasSuffix("|") ? 1 : 0)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return Table(section: section, rows: rows)
    }
}
