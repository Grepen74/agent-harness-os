import AgentOSCore

/// Ledger facts that the current working state no longer retains.
struct BenchmarkLedgerHistory {
    struct NodeHistory {
        var agentRuns: Set<RunID> = []
        var singleChecks: Set<RunID> = []
        var batchChecks = 0
        var costsAtProof: [RunCostUnit: Double]?
        var interrupted = false
        var pendingEscalation = false
        var pendingInput = false
        var pendingReview: String?
        var previousWasInfrastructureFinish = false

        var landingAttempts: Int { singleChecks.count + batchChecks }
        var stoppedForPerson: Bool { interrupted || pendingEscalation || pendingInput || pendingReview != nil }
    }

    private(set) var nodes: [NodeID: NodeHistory] = [:]
    private(set) var costs: [RunCostUnit: Double] = [:]
    private var unitsByRun: [RunID: Set<RunCostUnit>] = [:]
    private var startedRuns: Set<RunID> = []
    private var safeStopped = false
    var agentRuns: Int { startedRuns.count }

    init(records: [RecordedEvent]) {
        for record in records {
            recordEvent(record.event)
        }
    }

    func runsNotCovered(by unit: RunCostUnit) -> [RunID] {
        unitsByRun.keys.filter { run in
            unitsByRun[run, default: []].contains { $0 != unit }
        }.sorted()
    }

    private mutating func recordEvent(_ event: LedgerEvent) {
        if let recorded = event.kind.recordedRunCosts {
            costs.merge(recorded.costs, uniquingKeysWith: +)
            unitsByRun[recorded.run, default: []].formUnion(recorded.costs.keys)
        }
        switch event.kind {
        case .previewStarted(_, _, let run):
            startedRuns.insert(run)
        case .runStarted(let run, let role) where role != .verifier:
            startedRuns.insert(run)
        case .landingBatchChecked(let check):
            for id in Set(check.nodes) { nodes[id, default: NodeHistory()].batchChecks += 1 }
        case .safeStopChanged(let reason):
            safeStopped = reason != nil
            if safeStopped {
                for id in nodes.keys where nodes[id]?.costsAtProof == nil {
                    nodes[id]?.interrupted = true
                }
            }
        default:
            break
        }

        guard let id = event.node else { return }
        var node = nodes[id, default: NodeHistory()]
        switch event.kind {
        case .runStarted(let run, let role) where role != .verifier:
            node.agentRuns.insert(run)
        case .phaseChanged(to: .proven):
            if node.costsAtProof == nil {
                node.costsAtProof = costs
                if safeStopped { node.interrupted = true }
            }
        case .phaseChanged, .replanned:
            node.costsAtProof = nil
            if safeStopped { node.interrupted = true }
        case .nodeCreated:
            if safeStopped { node.interrupted = true }
        case .questionsRaised(_, let questions) where !questions.isEmpty:
            node.interrupted = true
        case .catchUpConflicted:
            node.interrupted = true
        case .flagSet(.needsInput, _):
            node.pendingInput = true
        case .flagCleared(.needsInput):
            if node.pendingInput && !Self.isBenchmarkApproval(event.by) { node.interrupted = true }
            node.pendingInput = false
        case .flagSet(.escalated, _):
            node.pendingEscalation = true
            if !node.previousWasInfrastructureFinish { node.interrupted = true }
        case .flagCleared(.escalated):
            if node.pendingEscalation && event.by != .reconciler { node.interrupted = true }
            node.pendingEscalation = false
        case .humanReviewRequested(let commit):
            node.pendingReview = commit
        case .humanReviewApproved(let commit) where node.pendingReview == commit:
            if !Self.isBenchmarkApproval(event.by) { node.interrupted = true }
            node.pendingReview = nil
        case .evidenceRecorded(let evidence), .landingReworkNeeded(let evidence):
            if Self.isSingleLandingCheck(evidence.check) { node.singleChecks.insert(evidence.checkedBy) }
        default:
            break
        }
        // The reconciler identifies an infrastructure escalation by the previous event on the same node.
        if case .runFinished(_, let outcome) = event.kind {
            node.previousWasInfrastructureFinish = Self.isInfrastructureOutcome(outcome)
        } else {
            node.previousWasInfrastructureFinish = false
        }
        nodes[id] = node
    }

    private static func isInfrastructureOutcome(_ outcome: String) -> Bool {
        switch outcome {
        case "landing infrastructure problem", "unreliable tests", "runner crash": true
        default: outcome.hasPrefix("workspace problem: ")
        }
    }

    private static func isSingleLandingCheck(_ name: String) -> Bool {
        (name.hasPrefix("all tests on latest ") && name.hasSuffix(" (landing)"))
            || name == "landing failure diagnosis"
    }

    private static func isBenchmarkApproval(_ author: Participant) -> Bool {
        switch author {
        case .benchmark, .human("benchmark"): true
        default: false
        }
    }
}
