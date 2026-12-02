import AgentOSCore
import SwiftUI

struct PolicyBudgetSection: View {
    let budget: RunBudget
    let used: Double
    let history: [RecordedEvent]

    var body: some View {
        Section("Budget") {
            Text("Used \(budget.unit.formatAmount(used)) of \(budget.summary)")
            Text("Amounts in different units are not converted or compared.")
                .foregroundStyle(.secondary)
            let uncovered = uncoveredRunCosts
            if !uncovered.isEmpty {
                Text("Run costs not covered by the budget").font(.headline)
                ForEach(uncovered.keys.sorted(), id: \.self) { run in
                    let costs = uncovered[run, default: [:]]
                    let amounts = RunCostUnit.allCases.compactMap { unit in costs[unit].map(unit.formatAmount) }
                    Text("\(run): \(amounts.joined(separator: ", "))").textSelection(.enabled)
                }
            }
        }
    }

    private var uncoveredRunCosts: [RunID: [RunCostUnit: Double]] {
        var result: [RunID: [RunCostUnit: Double]] = [:]
        for record in history {
            guard let reported = record.event.kind.recordedRunCosts else { continue }
            for (unit, amount) in reported.costs where unit != budget.unit {
                result[reported.run, default: [:]][unit, default: 0] += amount
            }
        }
        return result
    }
}
