import AgentOSCore

extension BenchmarkReport {
    public static func build(from runs: [EntryRun], allowModified: Bool, harnessBuild: HarnessBuild) -> BenchmarkReport {
        build(from: runs, allowModified: allowModified, harnessBuild: harnessBuild, setIdentity: nil)
    }

    static func build(from runs: [EntryRun], allowModified: Bool, harnessBuild: HarnessBuild,
                      setIdentity: SetIdentity?) -> BenchmarkReport {
        var configurationParts: [String: RunConfigurationParts] = [:]
        let scored = runs.map { score($0, configurationParts: &configurationParts) }
        let categories = Category.allCases.map { category in
            CategoryTotals(category: category, totals: totals(for: scored.filter { $0.entry.category == category }))
        }
        return BenchmarkReport(harnessBuild: harnessBuild, allowModified: allowModified,
                               setName: setIdentity?.name, setIdentity: setIdentity, configurationParts: configurationParts,
                               entryRuns: scored.map(\.entry), categories: categories, overall: totals(for: scored))
    }

    private struct ScoredRun {
        let entry: EntryResult
        let agentRuns: Int
    }

    private static func score(_ run: EntryRun, configurationParts: inout [String: RunConfigurationParts]) -> ScoredRun {
        let history = BenchmarkLedgerHistory(records: run.ledger)
        let budget = RunBudget(amount: run.entry.budget, unit: run.entry.budgetUnit)
        let overBudget = history.costs[budget.unit, default: 0] >= budget.amount
        let baseline: String
        let baselinePassed: Bool?
        let leaves: [Leaf]
        switch run.baseline {
        case .passed:
            baseline = "passed"
            baselinePassed = true
            let state = WorkingState(replaying: run.ledger)
            let nodes = state.creationOrder.compactMap { state.nodes[$0] }.filter { $0.spec.kind == .leaf }
            if nodes.isEmpty {
                if let root = state.roots.first {
                    leaves = [leaf(root, in: state, history: history, budget: budget,
                                   overBudget: overBudget, proven: false, configurationParts: &configurationParts)]
                } else {
                    let reason = run.reason ?? state.safeStop ?? "No requirement recorded"
                    leaves = [Leaf(nodeID: run.entry.id, ticket: run.entry.id, title: run.entry.title,
                                   proven: false, completedUnattended: false, stopReason: overBudget ? "over budget" : reason,
                                   integration: false, costs: [:], agentRuns: 0, landingAttempts: 0,
                                   configurationFingerprints: [])]
                }
            } else {
                leaves = nodes.map {
                    leaf($0, in: state, history: history, budget: budget, overBudget: overBudget,
                         proven: $0.phase == .proven, configurationParts: &configurationParts)
                }
            }
        case .failed:
            baseline = "baseline fails"
            baselinePassed = false
            leaves = []
        case .setupFailed(let reason):
            baseline = reason
            baselinePassed = nil
            leaves = []
        }
        let entry = EntryResult(entryID: run.entry.id, title: run.entry.title, category: run.entry.category,
                                runNumber: run.runNumber, baselineResult: baseline, budget: budget.amount,
                                budgetUnit: budget.unit, costs: history.costs,
                                runsNotCoveredByBudget: history.runsNotCovered(by: budget.unit),
                                overBudget: overBudget, wallTime: run.wallTime, leaves: leaves,
                                repository: run.repository, storage: run.storage, baselinePassed: baselinePassed,
                                reason: run.reason ?? (baselinePassed == true ? (overBudget ? "over budget" : nil) : baseline),
                                setEntry: run.entry.setEntry)
        return ScoredRun(entry: entry, agentRuns: history.agentRuns)
    }

    private static func leaf(_ node: NodeState, in state: WorkingState, history: BenchmarkLedgerHistory,
                             budget: RunBudget, overBudget: Bool, proven: Bool,
                             configurationParts: inout [String: RunConfigurationParts]) -> Leaf {
        let work = history.nodes[node.id]
        let withinBudgetAtProof = work?.costsAtProof.map { $0[budget.unit, default: 0] < budget.amount } == true
        let completed = proven && work?.stoppedForPerson == false && withinBudgetAtProof
        let reason: String
        if proven {
            reason = "Done"
        } else if overBudget {
            reason = "over budget"
        } else {
            let status = state.status(of: node)
            let details = Flag.allCases.compactMap { node.flags[$0] }
            reason = ([status] + details + [state.safeStop].compactMap { $0 }).joined(separator: ": ")
        }
        let runs = work?.agentRuns ?? []
        let configurations = runs.compactMap { state.runConfigurations[$0] }
        for configuration in configurations {
            configurationParts[configuration.fingerprint] = configuration.parts
        }
        let fingerprints = Set(configurations.map(\.fingerprint)).sorted()
        return Leaf(nodeID: node.id, ticket: node.ticket, title: node.spec.title, proven: proven,
                    completedUnattended: completed, stopReason: reason, integration: node.spec.integration,
                    costs: node.recordedCosts, agentRuns: runs.count, landingAttempts: work?.landingAttempts ?? 0,
                    configurationFingerprints: fingerprints)
    }

    private static func totals(for runs: [ScoredRun]) -> Totals {
        let started = runs.reduce(0) { $0 + $1.entry.leaves.count }
        let completed = runs.reduce(0) { $0 + $1.entry.leaves.count(where: \.completedUnattended) }
        return Totals(leavesStarted: started, leavesCompletedUnattended: completed,
                      shareCompletedUnattended: started == 0 ? nil : Double(completed) / Double(started),
                      costs: runs.reduce(into: [:]) { $0.merge($1.entry.costs, uniquingKeysWith: +) },
                      agentRuns: runs.reduce(0) { $0 + $1.agentRuns })
    }
}
