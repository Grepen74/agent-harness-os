import AgentOSCore

public enum BenchmarkComparison {
    /// Summarizes two already-paired benchmark reports.
    public static func markdown(baseline: BenchmarkReport, candidate: BenchmarkReport) -> String {
        markdown(baseline: baseline, candidate: candidate, details: [])
    }

    static func markdown(baseline: BenchmarkReport, candidate: BenchmarkReport, details: [String]) -> String {
        let overall = (baseline: Totals(baseline), candidate: Totals(candidate))
        let categories = BenchmarkReport.Category.allCases.map { category in
            (category: category, baseline: Totals(baseline, category: category),
             candidate: Totals(candidate, category: category))
        }
        let costUnits = Set(overall.baseline.costs.keys).union(overall.candidate.costs.keys)
        let savesEnough: Bool?
        if costUnits.count == 1, let unit = costUnits.first,
           let before = overall.baseline.costs[unit], let after = overall.candidate.costs[unit] {
            savesEnough = before > 0 && after <= before * 0.9
        } else {
            savesEnough = nil
        }

        let difference = overall.candidate.completed - overall.baseline.completed
        let verdict: String
        if difference < 0 {
            verdict = "worse"
        } else if (difference > 0 && categories.allSatisfy { $0.candidate.completed >= $0.baseline.completed })
            || (savesEnough == true && categories.allSatisfy { $0.candidate.completed == $0.baseline.completed }) {
            verdict = "better"
        } else {
            verdict = "not shown to be better"
        }

        let name = (baseline.setIdentity?.name ?? baseline.setName).map { ": \(BenchmarkReport.escape($0))" } ?? ""
        var sections = ["# Benchmark comparison\(name)\nVerdict: \(verdict)"]
        if savesEnough == nil {
            if costUnits.count > 1 {
                sections.append("The cost clause does not apply because the cost units differ. No amounts are converted.")
            } else {
                sections.append("The cost clause does not apply because one or both sides have no recorded cost.")
            }
        }
        sections += details
        sections += ["## Overall", table(baseline: overall.baseline, candidate: overall.candidate)]
        for totals in categories {
            sections += ["## \(totals.category.rawValue)", table(baseline: totals.baseline, candidate: totals.candidate)]
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    private struct Totals {
        let completed: Int
        let costs: [RunCostUnit: Double]
        let agentRuns: Int
        let landingAttempts: Int

        init(_ report: BenchmarkReport, category: BenchmarkReport.Category? = nil) {
            let totals: BenchmarkReport.Totals? = if let category {
                report.categories.first { $0.category == category }?.totals
            } else {
                report.overall
            }
            completed = totals?.leavesCompletedUnattended ?? 0
            costs = totals?.costs ?? [:]
            agentRuns = totals?.agentRuns ?? 0
            landingAttempts = report.entryRuns.reduce(0) { attempts, run in
                guard category == nil || run.category == category else { return attempts }
                return run.leaves.reduce(attempts) { $0 + $1.landingAttempts }
            }
        }

        func row(_ side: String) -> [String] {
            [side, String(completed), RunCostUnit.formatTotals(costs), String(agentRuns), String(landingAttempts)]
        }
    }

    private static func table(baseline: Totals, candidate: Totals) -> String {
        BenchmarkReport.table(["Side", "Completed unattended", "Cost", "Agent runs", "Landing attempts"],
                              [baseline.row("Baseline"), candidate.row("Candidate"),
                               ["Difference", String(candidate.completed - baseline.completed), "", "", ""]])
    }
}
