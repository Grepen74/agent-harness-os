extension Reconciler {
    func costComment(for parent: NodeState, in state: WorkingState) -> String {
        let breakdown = state.subtree(of: parent.id)
        let leaves = breakdown.filter { $0.spec.kind == .leaf }
        let composites = breakdown.filter { $0.spec.kind == .composite }
        let compositeCosts = composites.reduce(into: [RunCostUnit: Double]()) {
            $0.merge($1.recordedCosts, uniquingKeysWith: +)
        }
        let compositeMissingCosts = composites.reduce(0) { $0 + $1.runsWithoutRecordedCost }
        let total = leaves.reduce(into: compositeCosts) {
            $0.merge($1.recordedCosts, uniquingKeysWith: +)
        }
        let lowerBound = breakdown.contains { $0.runsWithoutRecordedCost > 0 } ? "at least " : ""
        // Keep the legacy zero for empty rows when the requirement has no non-credit costs.
        let emptyCosts: [RunCostUnit: Double] = total.keys.allSatisfy { $0 == .aiCredits } ? [.aiCredits: 0] : [:]
        func amount(_ costs: [RunCostUnit: Double], missingRuns: Int = 0) -> String {
            RunCostUnit.formatTotals(costs.isEmpty ? emptyCosts : costs, missingRuns: missingRuns)
        }
        let rows = leaves.map {
            "\(workLink($0)): \(amount($0.recordedCosts, missingRuns: $0.runsWithoutRecordedCost))"
        }
        return (rows + [
            "**Breakdown:** \(amount(compositeCosts, missingRuns: compositeMissingCosts))",
            "**Total:** \(lowerBound)\(amount(total))",
        ]).joined(separator: "\n")
    }
}
